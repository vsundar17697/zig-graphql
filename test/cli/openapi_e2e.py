"""OpenAPI and route tooling (G3.21): a route created with the CLI, called, and
described identically to every reader; the document scoped to its role; and
changes that would break an existing client refused.

    zig build && python3 test/cli/openapi_e2e.py
"""
import contextlib
import hashlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
import replay  # noqa: E402

SEED = """
CREATE TYPE mood AS ENUM ('calm', 'keen');
CREATE TABLE item (id int PRIMARY KEY, owner int NOT NULL, name text NOT NULL, big bigint, state mood,
  extra jsonb, secret text);
INSERT INTO item VALUES (1, 1, 'first', 9223372036854775807, 'calm', '{"a":1}', 'hidden'),
  (2, 2, 'second', NULL, NULL, NULL, 'hidden');
"""
VISIBLE = ["id", "name", "big", "state", "extra"]
METADATA = {"version": 1, "tables": ["item"], "pages": ["item"], "global_ids": [{"table": "item", "type": "item"}],
            "roles": [{"name": "user", "select": [{"collection": "item", "columns": VISIBLE,
                                                   "predicate": {"owner": {"_eq": {"session": "x-hasura-user-id"}}}}]}]}
BY_ID = "query($id: Int!) { item_by_pk(id: $id) { id name big state extra } }"


def route(name="item", path="/api/v1/items/{id}", query=BY_ID, **more):
    return {"name": name, "method": "GET", "path": path, "query": query, **more}


def conforms(value, schema):
    """An example is a value its schema allows, for the keywords used here."""
    if "oneOf" in schema or "anyOf" in schema:
        return conforms(value, (schema.get("oneOf") or schema["anyOf"])[0])
    if "$ref" in schema or "type" not in schema:
        return
    allowed = schema["type"] if isinstance(schema["type"], list) else [schema["type"]]
    kind = {bool: "boolean", int: "integer", float: "number", str: "string", list: "array", dict: "object"}.get(type(value), "null")
    assert kind in allowed, (value, schema)
    if kind == "object":
        assert set(schema.get("required", [])) <= set(value), (value, schema)
        for name, inner in value.items():
            conforms(inner, schema["properties"][name])
    if kind == "array":
        for inner in value:
            conforms(inner, schema["items"])


def well_formed(spec):
    """What OpenAPI 3.1.1 requires of the parts this document uses."""
    seen = []

    def references(value):
        if isinstance(value, dict):
            if "$ref" in value:
                target = spec
                for part in value["$ref"].removeprefix("#/").split("/"):
                    target = target[part]
            for inner in value.values():
                references(inner)
        elif isinstance(value, list):
            for inner in value:
                references(inner)

    references(spec)
    assert spec["openapi"] == "3.1.1" and spec["info"]["title"] and spec["info"]["version"]
    for path, item in spec["paths"].items():
        assert path.startswith("/") and set(item) <= {"get", "put", "post", "delete", "patch"}, (path, list(item))
        names = [segment[1:-1] for segment in path.split("/") if segment.startswith("{")]
        for operation in item.values():
            seen.append(operation["operationId"])
            parameters = operation.get("parameters", [])
            assert len({(p["name"], p["in"]) for p in parameters}) == len(parameters), parameters
            assert sorted(p["name"] for p in parameters if p["in"] == "path") == sorted(names), (path, parameters)
            assert all(p["in"] in ("path", "query", "header") and "schema" in p and (p["in"] != "path" or p["required"]) for p in parameters)
            for content in [operation.get("requestBody", {})] + list(operation["responses"].values()):
                for found in content.get("content", {}).values():
                    conforms(found["example"], found["schema"])
            for status, response in operation["responses"].items():
                assert status == "default" or (len(status) == 3 and status.isdigit()), status
                assert "$ref" in response or response["description"], response
    assert len(seen) == len(set(seen)), seen
    for requirement in spec["security"]:
        assert set(requirement) <= set(spec["components"]["securitySchemes"]), requirement


def main():
    password, secret = secrets.token_hex(32), secrets.token_hex(32)
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        directory = Path(directory)
        db = replay.docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                           "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(replay.docker, "rm", "-f", "-v", db)
        replay.wait(lambda: subprocess.run(
            ["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0,
            "database startup")
        subprocess.run(["docker", "exec", "-i", db, "psql", "-q", "-v", "ON_ERROR_STOP=1", "-U", "pggql"],
                       input=SEED, text=True, check=True, stdout=subprocess.DEVNULL)
        database_port = replay.port(db, 5432)
        replay.bind("pggql", "127.0.0.1", database_port, "pggql", password)
        served = directory / "metadata.json"
        served.write_text(json.dumps(METADATA))
        public, management = replay.free_port(), replay.free_port()
        log = directory / "server.log"
        with log.open("w") as sink:
            server = subprocess.Popen([str(ROOT / "zig-out/bin/pg-gql-server")], stdout=sink, stderr=sink, env={
                "PG_GQL_DB_HOST": "127.0.0.1", "PG_GQL_DB_PORT": database_port, "PG_GQL_DB_USER": "pggql",
                "PG_GQL_DB_PASSWORD": password, "PG_GQL_DB_NAME": "pggql", "PG_GQL_ADMIN_SECRET": secret,
                "PG_GQL_METADATA_FILE": str(served), "PG_GQL_LISTEN_HOST": "127.0.0.1", "PG_GQL_LISTEN_PORT": public,
                "PG_GQL_MANAGEMENT_PORT": management, "PG_GQL_CURSOR_KEYS": "k" * 40})
        scope.callback(server.wait, timeout=10)
        scope.callback(server.terminate)
        url, admin = "http://127.0.0.1:" + public, "http://127.0.0.1:" + management
        replay.wait(lambda: server.poll() is not None or replay.http_ok(url + "/readyz"), "server")
        assert server.poll() is None, log.read_text()

        def cli(*args, expect=0):
            done = subprocess.run([str(ROOT / "zig-out/bin/pg-gql"), *map(str, args)], capture_output=True, timeout=60,
                                  env={"PG_GQL_ADMIN_SECRET": secret, "PATH": os.environ["PATH"]})
            assert done.returncode == expect, (args, done.returncode, done.stdout, done.stderr)
            return done.stdout

        def answer(*args, **kwargs):
            return json.loads(cli(*args, **kwargs))

        def file(name, value):
            path = directory / name
            path.write_text(value if isinstance(value, str) else json.dumps(value))
            return path

        def revision():
            return answer("status", admin)["revision"]

        def fetch(path, base=None, method="GET", **headers):
            request = urllib.request.Request((base or url) + path, method=method,
                                             headers={"x-hasura-admin-secret": secret, **headers})
            try:
                with urllib.request.urlopen(request, timeout=15) as response:
                    return response.status, response.read(), response.headers
            except urllib.error.HTTPError as error:
                return error.code, error.read(), error.headers

        user = {"x-hasura-role": "user", "x-hasura-user-id": "1"}
        before = revision()

        # A route is created by the CLI and answers as a resource.
        assert fetch("/api/v1/items/1")[0] == 404
        created = answer("route", admin, file("route.json", route()), "--expect", before)
        assert created["revision"] != before, created
        status, body, sent = fetch("/api/v1/items/1", **user)
        assert status == 200 and json.loads(body) == {"id": 1, "name": "first", "big": 9223372036854775807,
                                                      "state": "calm", "extra": {"a": 1}}, (status, body)
        assert sent["cache-control"] == "no-store", sent
        assert cli("request", url, "/api/v1/items/1", "--role", "user", "--session", json.dumps({"x-hasura-user-id": "1"})) == body + b"\n"
        problem = json.loads(cli("request", url, "/api/v1/items/2", "--role", "user",
                                 "--session", json.dumps({"x-hasura-user-id": "1"}), expect=2))
        assert problem["status"] == 404 and problem["code"] == "not_found", problem
        assert fetch("/api/v1/items/x")[0] == 400 and fetch("/api/v1/items/1?nope=1")[0] == 400
        status, body, sent = fetch("/api/v1/items/1", method="HEAD", **user)
        assert status == 200 and body == b"" and int(sent["content-length"]) > 0, (status, sent)
        status, body, sent = fetch("/api/v1/items/1", method="OPTIONS")
        assert sent["allow"] == "GET, HEAD, OPTIONS", (status, dict(sent))
        assert fetch("/api/v1/items/1", method="DELETE")[0] == 405

        # A value only the database can judge is still the caller's mistake.
        answer("route", admin, file("state.json", route("by_state", "/api/v1/states/{state}",
               "query($state: mood!) { item(where: {state: {_eq: $state}}) { id } }")), "--expect", revision())
        assert json.loads(fetch("/api/v1/states/calm")[1]) == [{"id": 1}]
        status, body, _ = fetch("/api/v1/states/furious")
        assert status == 400 and json.loads(body)["code"] == "data_exception", (status, body)
        answer("revert", admin, created["revision"], "--expect", revision())

        exported = cli("openapi", admin)
        assert cli("openapi", admin) == exported
        status, direct, _ = fetch("/openapi", admin)
        assert status == 200 and direct == exported, status
        assert fetch("/openapi", admin, **{"x-hasura-admin-secret": "wrong"})[0] == 401
        assert fetch("/openapi")[0] == 404  # Not on the public listener.
        spec = json.loads(exported)
        well_formed(spec)
        well_formed(json.loads(cli("openapi", admin, "--role", "user")))
        # The revision names the document it serves.
        assert answer("status", admin)["openapi"] == hashlib.sha256(exported).hexdigest()
        assert spec["openapi"] == "3.1.1" and spec["info"] == {"title": "pg-gql application", "version": "v1", "x-role": "admin"}, spec["info"]
        assert list(spec["paths"]) == ["/api/v1/items/{id}", "/api/v1/objects/{globalId}", "/api/v1/pages/item"], list(spec["paths"])
        operations = [op["operationId"] for item in spec["paths"].values() for op in item.values()]
        assert operations == ["item", "get_object", "list_item_page"], operations
        shape = spec["paths"]["/api/v1/items/{id}"]["get"]["responses"]["200"]["content"]["application/json"]["schema"]
        assert shape["required"] == VISIBLE and shape["type"] == "object", shape
        assert shape["properties"]["big"] == {"type": ["integer", "null"], "format": "int64"}, shape
        assert shape["properties"]["state"] == {"type": ["string", "null"]}, shape
        assert shape["properties"]["extra"] == {} and shape["properties"]["name"] == {"type": "string"}, shape

        # A role sees its own columns and nothing it does not.
        scoped = cli("openapi", admin, "--role", "user")
        assert b'"secret"' not in scoped and b'"owner"' not in scoped and json.loads(scoped)["info"]["x-role"] == "user", scoped[:200]
        assert b'"secret"' in exported
        assert answer("openapi", admin, "--role", "nobody", expect=2) == {"error": "UnknownRole"}
        # What the document says of a page is what a page returns.
        row = json.loads(scoped)["paths"]["/api/v1/pages/item"]["get"]["responses"]["200"]["content"]["application/json"]["schema"]
        status, body, _ = fetch("/api/v1/pages/item?first=5", **user)
        assert status == 200 and set(json.loads(body)["items"][0]) <= set(row["properties"]["items"]["items"]["properties"]), body

        # A stale baseline shows what changed; additions break nothing.
        baseline = file("baseline.json", exported.decode())
        now = revision()
        answer("route", admin, file("names.json", route("names", "/api/v1/names",
               "query { item(order_by: {id: asc}) { name } }")), "--expect", now)
        assert answer("openapi", admin, "--against", baseline) == {"breaking": []}
        assert hashlib.sha256(cli("openapi", admin)).digest() != hashlib.sha256(exported).digest()
        assert json.loads(fetch("/api/v1/names", **user)[1]) == [{"name": "first"}]

        # Removing a field, a route or a parameter's type is refused.
        baseline = file("baseline.json", cli("openapi", admin).decode())
        now = revision()
        narrower = route(query="query($id: Int!) { item_by_pk(id: $id) { id name } }")
        refused = answer("route", admin, file("narrow.json", narrower), "--expect", now, expect=2)
        assert refused == {"error": "BreakingChange", "breaking": ["GET /api/v1/items/{id}"]}, refused
        moved = answer("route", admin, file("moved.json", route(path="/api/v1/things/{id}")), "--expect", now, expect=2)
        assert moved["breaking"] == ["GET /api/v1/items/{id}"], moved
        current = json.loads(served.read_text())
        dropped = dict(current, endpoints=[])
        refused = answer("apply", admin, file("dropped.json", dropped), "--expect", now, expect=2)
        assert sorted(refused["breaking"]) == ["GET /api/v1/items/{id}", "GET /api/v1/names"], refused
        assert revision() == now and json.loads(served.read_text()) == current
        # A role losing access is never held back by the version.
        less = json.loads(json.dumps(current))
        less["roles"][0]["select"][0]["columns"] = ["id", "name", "big", "state"]
        tightened = answer("apply", admin, file("less.json", less), "--expect", now)["revision"]
        assert b'"extra"' not in cli("openapi", admin, "--role", "user").split(b'"/api/v1/pages/item"')[1]
        # The same edit is a break for that role's clients, and says so.
        role_baseline = file("user.json", scoped.decode())
        assert answer("openapi", admin, "--role", "user", "--against", role_baseline, expect=2)["breaking"], "role diff"

        # A new version beside the old one, and the old one retired by date.
        second = route("item_v2", "/api/v2/items/{id}")
        assert answer("route", admin, file("v2.json", second), "--expect", tightened, expect=2)["error"], "only /api/v1/ exists"
        # A route leaves after its announced date, not before.
        future = answer("route", admin, file("future.json", route(sunset="2999-01-01")), "--expect", tightened)["revision"]
        operation = json.loads(cli("openapi", admin))["paths"]["/api/v1/items/{id}"]["get"]
        assert operation["deprecated"] is True and operation["x-sunset"] == "2999-01-01", operation
        kept = json.loads(served.read_text())
        kept["endpoints"] = [entry for entry in kept["endpoints"] if entry["name"] != "item"]
        assert answer("apply", admin, file("early.json", kept), "--expect", future, expect=2)["error"] == "BreakingChange"
        past = answer("route", admin, file("past.json", route(sunset="2020-01-01")), "--expect", future)["revision"]
        gone = answer("apply", admin, file("gone.json", kept), "--expect", past)["revision"]
        assert fetch("/api/v1/items/1")[0] == 404

        # Rolling back restores the earlier document to the byte, and the
        # operator may force a change the version would refuse.
        answer("revert", admin, before, "--expect", gone)
        assert revision() == before and list(json.loads(cli("openapi", admin))["paths"]) == ["/api/v1/objects/{globalId}", "/api/v1/pages/item"]
        answer("revert", admin, now, "--expect", before)
        assert cli("openapi", admin) == baseline.read_bytes()
        forced = answer("apply", admin, file("forced.json", dict(current, endpoints=[])), "--expect", now, "--allow-breaking")
        assert forced["revision"] != now, forced

        # Routes that would answer for each other or could not be described.
        for name, entry in {"pages": route(path="/api/v1/pages/item"), "write": route(method="POST"),
                            "date": route(sunset="soon"), "two": route(query="query { a: item { id } b: item { id } }"),
                            "operation": route("get_object")}.items():
            refused = answer("route", admin, file(name + ".json", entry), "--expect", forced["revision"], expect=2)
            assert refused["error"] != "BreakingChange" and revision() == forced["revision"], (name, refused)
    print("openapi e2e passed")


if __name__ == "__main__":
    main()
