"""Remote schemas (G5.02): what a composed service is sent, what a caller gets
back, and what a service that is slow, wrong or away does to the rest.

    zig build && python3 test/remote/remote_schema_e2e.py
"""
import base64
import contextlib
import hashlib
import hmac
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test", "test/replay"):
    sys.path.insert(0, str(ROOT / directory))
from bind import bind  # noqa: E402
import replay  # noqa: E402

SDL = """
type Query { pet(id: ID!, note: String): Pet  pets: [Pet!]!  broken: Int  slow: Int  must: Int! }
type Mutation { feed(id: ID!): Dog  rest(id: ID!): Dog }
type Dog { id: ID! name: String friend: Pet }
type Cat { id: ID! lives: Int }
union Pet = Dog | Cat
"""
# What `user` may use of it: one field, its second argument filled in, and part
# of one of the types it may answer.
PERMITTED = """
type Query { pet(id: ID!, note: String @preset(value: "x-hasura-user-id")): Pet }
type Dog { name: String }
union Pet = Dog
"""
CALLS = []
# What the service says next, by a word in the document it is sent.
ANSWERS = {}


class Service(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        CALLS.append({"path": self.path, "headers": {k.lower(): v for k, v in self.headers.items()}, **body})
        word = next((w for w in ANSWERS if w in body["query"]), None)
        status, answer, extra = ANSWERS.get(word, (200, {"data": {}}, {}))
        if status == "slow":
            time.sleep(4)
            status = 200
        data = answer if isinstance(answer, bytes) else json.dumps(answer).encode()
        with contextlib.suppress(OSError):
            self.send_response(status)
            for name, value in {"content-type": "application/json", "content-length": str(len(data)), **extra}.items():
                self.send_header(name, value)
            self.end_headers()
            self.wfile.write(data)


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Service)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    service = f"http://127.0.0.1:{server.server_address[1]}"
    password, key = secrets.token_hex(16), secrets.token_hex(32)
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        scope.callback(server.shutdown)
        db = replay.docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                           "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(replay.docker, "rm", "-f", "-v", db)
        replay.wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]
                                           ).returncode == 0, "database startup")
        replay.docker("exec", db, "psql", "-q", "-U", "pggql", "-d", "pggql", "-c", "CREATE DATABASE app")
        replay.docker("exec", db, "psql", "-q", "-U", "pggql", "-d", "app", "-c",
                      "CREATE TABLE todo (id serial PRIMARY KEY); INSERT INTO todo DEFAULT VALUES")
        db_port = replay.port(db, 5432)
        bind("app", "127.0.0.1", db_port, "pggql", password)

        remotes = [
            {"name": "pets", "url": service + "/pets", "sdl": SDL, "timeout_seconds": 2,
             "headers": [{"name": "x-key", "value_from_env": "PETS_KEY"}],
             "root_fields": {"prefix": "pets_"}, "type_names": {"prefix": "Pets"},
             "roles": [{"role": "user", "sdl": PERMITTED}]},
            {"name": "other", "url": service + "/other", "sdl": "type Query { seen: Int } type Mutation { poke: Int }",
             "forward_client_headers": True,
             "roles": [{"role": "user", "sdl": "type Query { seen: Int }"}]},
        ]
        file = Path(directory) / "metadata.json"

        def write(declared):
            file.write_text(json.dumps({
                "version": 1, "tables": ["todo"], "remote_schemas": declared,
                "endpoints": [
                    {"name": "feed", "method": "POST", "path": "/api/v1/feed", "query": "mutation { pets_feed(id: 1) { id } }"},
                    {"name": "pet", "method": "GET", "path": "/api/v1/pets/{id}", "query": "query($id: ID!) { pets_pet(id: $id) { ... on PetsDog { name } } }"},
                ] if declared == remotes else [],
                "roles": [{"name": r, "select": [{"collection": "todo", "columns": ["id"], "predicate": {}}]}
                          for r in ("user", "guest")]}))

        write(remotes)
        clean = {k: v for k, v in os.environ.items() if not k.startswith("PG")}
        environment = dict(clean, PG_GQL_DB_PORT=db_port, PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app",
                           PG_GQL_ADMIN_SECRET=key, PG_GQL_METADATA_FILE=str(file), PG_GQL_LISTEN_HOST="127.0.0.1",
                           PETS_KEY="k1", PG_GQL_JWT_HS256_KEY=secrets.token_hex(32), PG_GQL_JWT_ISSUER="i",
                           PG_GQL_JWT_AUDIENCE="a")
        log = open(Path(directory) / "server.log", "w+")
        scope.callback(log.close)

        def start():
            chosen = replay.free_port()
            process = subprocess.Popen([ROOT / "zig-out/bin/pg-gql-server"], stdout=subprocess.DEVNULL, stderr=log,
                                       env=dict(environment, PG_GQL_LISTEN_PORT=chosen))
            scope.callback(process.wait, timeout=30)
            scope.callback(process.kill)
            return process, "http://127.0.0.1:" + chosen

        process, url = start()
        replay.wait(lambda: process.poll() is not None or replay.http_ok(url + "/readyz"), "pg-gql startup")
        assert process.poll() is None, (log.seek(0), log.read()[-2000:])

        def ask(query, variables=None, role=None, answers=None, **extra):
            ANSWERS.clear()
            ANSWERS.update(answers or {})
            headers = {"x-hasura-admin-secret": key, **({"x-hasura-role": role} if role else {}), **extra}
            start_at = len(CALLS)
            answer = replay.post(url + "/v1/graphql", {"query": query, "variables": variables}, headers)["body"]
            return answer, CALLS[start_at:]

        def pets(data, **more):
            return {"pet": (200, {"data": data, **more}, {})}

        # One document, values apart, published names both ways, shaped to what
        # was asked: the local field beside it in the order asked.
        answer, calls = ask(
            'query($id: ID!, $n: String) { a: pets_pet(id: $id, note: $n) { __typename ... on PetsDog { name friend { ... on PetsCat { lives } __typename } } } todo { id } }',
            {"id": "7"},
            answers=pets({"a": {"__typename": "Dog", "secret": 1, "friend": {"__typename": "Cat", "lives": 9}, "name": "Rex"}}))
        assert answer == {"data": {"a": {"__typename": "PetsDog", "name": "Rex", "friend": {"lives": 9, "__typename": "PetsCat"}},
                                   "todo": [{"id": 1}]}}, (answer, log.seek(0), log.read()[-2000:])
        assert list(answer["data"]) == ["a", "todo"] and list(answer["data"]["a"]) == ["__typename", "name", "friend"], answer
        assert len(calls) == 1 and calls[0]["path"] == "/pets" and calls[0]["variables"] == {"v0": "7"}, calls
        assert calls[0]["query"].startswith("query($v0: ID!) { a: pet(id: $v0) ") and "... on Dog" in calls[0]["query"] \
            and "Pets" not in calls[0]["query"] and "todo" not in calls[0]["query"], calls[0]["query"]

        # A service that is not to see the caller's headers gets the declared ones
        # and the session variables, as v2 sends them.
        answer, calls = ask('{ pets_pets { __typename } seen }', answers={"pets": (200, {"data": {"pets_pets": []}}, {}),
                                                                        "seen": (200, {"data": {"seen": 3}}, {})},
                            cookie="c=1", **{"x-client-token": "t", "x-hasura-user-id": "u9"})
        assert answer == {"data": {"pets_pets": [], "seen": 3}}, answer
        first, second = calls
        assert first["headers"]["x-key"] == "k1" and not {"x-client-token", "cookie", "x-hasura-admin-secret"} & set(first["headers"]), first
        assert first["headers"]["x-hasura-user-id"] == "u9" and first["headers"]["x-hasura-role"] == "admin", first
        assert second["headers"]["x-client-token"] == "t" and second["headers"]["cookie"] == "c=1", second
        assert "x-hasura-admin-secret" not in second["headers"] and "x-key" not in second["headers"], second

        # A signed caller's own headers cannot add to its session, which a service
        # would take as said by pg-gql.
        def part(value):
            return base64.urlsafe_b64encode(json.dumps(value).encode()).rstrip(b"=").decode()

        signed = part({"alg": "HS256", "typ": "JWT"}) + "." + part({
            "iss": "i", "aud": "a", "sub": "s", "exp": int(time.time()) + 300,
            "https://hasura.io/jwt/claims": {"x-hasura-default-role": "user", "x-hasura-allowed-roles": ["user"],
                                             "x-hasura-user-id": "u7"}})
        mac = hmac.new(environment["PG_GQL_JWT_HS256_KEY"].encode(), signed.encode(), hashlib.sha256).digest()
        ANSWERS.clear()
        ANSWERS["seen"] = (200, {"data": {"seen": 4}}, {})
        start_at = len(CALLS)
        answer = replay.post(url + "/v1/graphql", {"query": "{ seen }"}, {
            "authorization": "Bearer " + signed + "." + base64.urlsafe_b64encode(mac).rstrip(b"=").decode(),
            "x-hasura-org-id": "spoofed", "x-hasura-user-id": "u8", "x-client-token": "t"})["body"]
        assert answer == {"data": {"seen": 4}}, (answer, log.seek(0), log.read()[-2000:])
        sent = CALLS[start_at]["headers"]
        assert sent["x-hasura-user-id"] == "u7" and sent["x-hasura-role"] == "user" and sent["x-client-token"] == "t", sent
        assert "x-hasura-org-id" not in sent, sent

        # A service's own errors keep their paths; its locations are dropped.
        answer, _ = ask('{ pets_broken todo { id } }', answers={"broken": (200, {"data": {"pets_broken": None}, "errors": [
            {"message": "no", "path": ["pets_broken"], "locations": [{"line": 1, "column": 2}], "extensions": {"code": "X"}}]}, {})})
        assert answer == {"data": {"pets_broken": None, "todo": [{"id": 1}]},
                          "errors": [{"message": "no", "path": ["pets_broken"], "extensions": {"code": "X"}}]}, answer

        failed = {"message": "remote request failed", "path": ["pets_broken"], "extensions": {"code": "remote-schema-error"}}
        for label, scripted in (("status", (500, {"oops": 1}, {})), ("not JSON", (200, b"<html>", {})),
                                ("redirect", (302, {}, {"location": service + "/elsewhere"}))):
            answer, calls = ask('{ pets_broken todo { id } }', answers={"broken": scripted})
            assert answer == {"data": {"pets_broken": None, "todo": [{"id": 1}]}, "errors": [failed]}, (label, answer)
            assert [c["path"] for c in calls] == ["/pets"], (label, calls)

        # A stored operation may be a service's too, to read or to write.
        def rest(path, body=None, role=None, **extra):
            headers = {"x-hasura-admin-secret": key, **({"x-hasura-role": role} if role else {}), **extra}
            try:
                with urllib.request.urlopen(urllib.request.Request(url + path, body, {"content-type": "application/json", **headers}), timeout=15) as response:
                    return response.status, json.loads(response.read())
            except urllib.error.HTTPError as error:
                with error:
                    return error.code, json.loads(error.read())

        ANSWERS.clear()
        ANSWERS.update(feed=(200, {"data": {"pets_feed": {"id": "1"}}}, {}), pet=(200, {"data": {"pets_pet": {"name": "Rex", "secret": 1}}}, {}))
        fed, seen, permitted = rest("/api/v1/feed", b"{}"), rest("/api/v1/pets/7"), rest("/api/v1/pets/7", role="user", **{"x-hasura-user-id": "u1"})
        assert fed == (200, {"id": "1"}) and seen == permitted == (200, {"name": "Rex"}), (fed, seen, permitted)
        assert [c["variables"] for c in CALLS[-2:]] == [{"v0": "7"}, {"v0": "7", "v1": "u1"}], CALLS[-2:]
        assert rest("/api/v1/feed", b"{}", role="user")[0] == rest("/api/v1/pets/7", role="guest")[0] == 403

        # Whatever its error says of itself, a REST caller gets a problem document.
        for extensions, status, code in ((None, 503, "unavailable"), ({"foo": 1}, 503, "unavailable"), ({"code": 7}, 500, "unexpected"),
                                         ("text", 503, "unavailable"), ({"code": "validation-failed"}, 400, "validation_failed")):
            told = {"message": "no", "path": ["pets_feed"], **({"extensions": extensions} if extensions else {})}
            ANSWERS.clear()
            ANSWERS["feed"] = (200, {"data": {"pets_feed": None}, "errors": [told]}, {})
            found, problem = rest("/api/v1/feed", b"{}")
            assert (found, problem["code"], problem["detail"]) == (status, code, "no"), (extensions, problem)

        started = time.monotonic()
        answer, _ = ask('{ pets_slow todo { id } seen }', answers={"slow": ("slow", {"data": {"pets_slow": 1}}, {}),
                                                                  "seen": (200, {"data": {"seen": 1}}, {})})
        assert time.monotonic() - started < 3.5 and answer["data"] == {"pets_slow": None, "todo": [{"id": 1}], "seen": 1}, answer

        # A field that may not be null takes the answer with it.
        answer, _ = ask('{ pets_must todo { id } }', answers={"must": (500, {}, {})})
        assert answer["data"] is None and answer["errors"][0]["path"] == ["pets_must"], answer

        # So does a required field the service leaves out without saying why, and
        # any field it leaves out is a failure rather than an empty answer.
        for data in ({}, {"pets_must": None}):
            answer, _ = ask('{ pets_must }', answers={"must": (200, {"data": data}, {})})
            assert answer == {"data": None, "errors": [dict(failed, path=["pets_must"])]}, answer
        answer, _ = ask('{ pets_broken }', answers={"broken": (200, {"data": {}}, {})})
        assert answer == {"data": {"pets_broken": None}, "errors": [failed]}, answer

        # Mutations: one service's fields only, in one document.
        answer, calls = ask('mutation { x: pets_feed(id: 1) { id } y: pets_rest(id: 2) { id } __typename }',
                            answers={"feed": (200, {"data": {"x": {"id": "1"}, "y": {"id": "2"}}}, {})})
        assert answer == {"data": {"x": {"id": "1"}, "y": {"id": "2"}, "__typename": "mutation_root"}}, answer
        assert len(calls) == 1 and calls[0]["query"].startswith("mutation("), calls
        for query in ('mutation { pets_feed(id: 1) { id } poke }',
                      'mutation { pets_feed(id: 1) { id } delete_todo(where: {}) { affected_rows } }'):
            answer, calls = ask(query)
            assert "errors" in answer and not calls, (query, answer)

        # A role has what it was permitted and nothing else, its preset filled
        # from its own session.
        answer, calls = ask('{ pets_pet(id: "1") { ... on PetsDog { name } } todo { id } }', role="user",
                            answers=pets({"pets_pet": {"name": "Rex", "id": "hidden"}}), **{"x-hasura-user-id": "u1"})
        assert answer == {"data": {"pets_pet": {"name": "Rex"}, "todo": [{"id": 1}]}}, (answer, log.seek(0), log.read()[-2000:])
        assert len(calls) == 1 and calls[0]["variables"] == {"v0": "1", "v1": "u1"} and "note: $v1" in calls[0]["query"], calls
        # No session, no call; and nothing hidden can be asked or set.
        for query, headers in (('{ pets_pet(id: "1") { __typename } }', {}),
                               ('{ pets_pet(id: "1", note: "u2") { __typename } }', {"x-hasura-user-id": "u1"}),
                               ('{ pets_pet(id: "1") { ... on PetsDog { id } } }', {"x-hasura-user-id": "u1"}),
                               ('{ pets_pet(id: "1") { ... on PetsCat { lives } } }', {"x-hasura-user-id": "u1"}),
                               ('{ pets_pets { __typename } }', {"x-hasura-user-id": "u1"}),
                               ('mutation { pets_feed(id: 1) { id } }', {"x-hasura-user-id": "u1"})):
            answer, calls = ask(query, role="user", **headers)
            assert "errors" in answer and not calls, (query, answer)
        answer, calls = ask('{ pets_pet(id: "1") { __typename } }', role="guest", **{"x-hasura-user-id": "u1"})
        assert "errors" in answer and not calls, answer
        for role, expected in ((None, ["PetsDog", "PetsCat"]), ("user", ["PetsDog"]), ("guest", None)):
            answer, calls = ask('{ __type(name: "PetsPet") { possibleTypes { name } } }', role=role)
            found = answer["data"]["__type"]
            assert not calls and (found and [t["name"] for t in found["possibleTypes"]]) == expected, (role, answer)
        answer, _ = ask('{ __schema { queryType { fields { name args { name } } } } }', role="user")
        published = {f["name"]: [a["name"] for a in f["args"]] for f in answer["data"]["__schema"]["queryType"]["fields"]}
        assert published["pets_pet"] == ["id"] and "pets_pets" not in published and "pets_must" not in published, published
        answer, calls = ask('{ pets_pet(id: 1) { ... on PetsDog { nope } } }')
        assert "errors" in answer and not calls, answer
        process.kill()
        process.wait()

        # The command writes a service's schema and says what has changed since
        # it was committed. Here the service is pg-gql itself.
        _, again = start()
        replay.wait(lambda: replay.http_ok(again + "/readyz"), "pg-gql restart")
        live = Path(directory) / "live.json"
        out = Path(directory) / "live.graphql"

        def written(sdl):
            live.write_text(json.dumps({"version": 1, "tables": [], "remote_schemas": [
                {"name": "self", "url": again + "/v1/graphql", "sdl": sdl,
                 "headers": [{"name": "x-hasura-admin-secret", "value_from_env": "SELF_KEY"}]}]}))
            done = subprocess.run([ROOT / "zig-out/bin/pg-gql", "remote-schema", live, "self", "--out", out],
                                  capture_output=True, text=True, timeout=60, env=dict(clean, SELF_KEY=key))
            assert done.returncode in (0, 2), (done.returncode, done.stdout, done.stderr)
            return done.returncode, json.loads(done.stdout)

        assert written("") == (0, {"committed": False})
        sdl = out.read_text()
        assert "union PetsPet = PetsDog | PetsCat" in sdl and "type todo {" in sdl, sdl
        assert written(sdl) == (0, {"differences": []})
        code, report = written(sdl.replace("  lives: Int\n", "  lives: String\n  gone: Int\n", 1))
        assert code == 2 and sorted(report["differences"]) == [
            "+ PetsCat.lives: Int", "- PetsCat.gone: Int", "- PetsCat.lives: String"], report

        # A service whose names are taken, or that is not to be trusted with the
        # request, stops the server starting.
        for declared in ([remotes[1], dict(remotes[1], name="again")], [dict(remotes[1], sdl="type Query { todo: Int }")],
                         [dict(remotes[1], url="http://example.internal/graphql")],
                         [dict(remotes[0], roles=[{"role": "user", "sdl": "type Query { more: Int }"}])]):
            write(declared)
            refused, _ = start()
            assert refused.wait(timeout=30) != 0, declared
        # Remote joins (G5.03) on the surfaces join_compare.py has no v2 for.
        def joined(**override):
            join = dict({"source": "todo", "name": "pet", "remote_schema": "pets",
                         "field": {"pet": {"arguments": {"id": "$id"}}}}, **override)
            file.write_text(json.dumps({
                "version": 1, "tables": ["todo"], "pages": ["todo"], "entities": ["todo"],
                "remote_schemas": remotes, "remote_relationships": [join],
                "action_types": [{"name": "Touched", "kind": "object", "fields": [{"name": "todoId", "type": "Int!"}],
                                  "relationships": [{"name": "todo", "kind": "object", "target": "todo",
                                                     "columns": [{"source": "todoId", "target": "id"}]}]}],
                "actions": [{"name": "touch", "operation": "mutation", "output": "Touched", "url": service + "/handler"}],
                "roles": [{"name": r, "select": [{"collection": "todo", "columns": ["id"], "predicate": {}}]}
                          for r in ("user", "guest")]}))

        environment["PG_GQL_CURSOR_KEYS"] = "k" * 40
        joined()
        process, url = start()
        try:
            replay.wait(lambda: process.poll() is None and replay.http_ok(url + "/readyz"), "pg-gql with a join")
        except RuntimeError:
            log.seek(0)
            print(log.read()[-3000:])
            raise
        one = {"f0": (200, {"data": {"f0": {"__typename": "Dog", "name": "Rex"}}}, {})}
        shown = {"__typename": "PetsDog", "name": "Rex"}
        selection = "pet { __typename ... on PetsDog { name } }"
        for name, query, path in (
                ("page", "{ todo_page(first: 5) { items { %s id } } }" % selection, ["todo_page", "items"]),
                ("entity", '{ _entities(representations: [{__typename: "todo", id: 1}]) { ... on todo { %s id } } }'
                 % selection, ["_entities"])):
            answer, calls = ask(query, answers=one)
            rows = answer.get("data") or {}
            for step in path:
                rows = rows.get(step)
            assert rows == [{"pet": shown, "id": 1}], (name, answer, log.seek(0), log.read()[-2000:])
            assert len(calls) == 1 and calls[0]["variables"] == {"v0": 1} and "f0: pet(id: $v0)" in calls[0]["query"], (name, calls)
        # The role's preset on an argument the join leaves free still applies, and
        # a variable the request leaves out is not sent as null.
        answer, calls = ask('{ todo { pet { __typename } } }', role="user", answers=one, **{"x-hasura-user-id": "u1"})
        assert answer == {"data": {"todo": [{"pet": {"__typename": "PetsDog"}}]}}, answer
        assert calls[0]["variables"] == {"v0": 1, "v1": "u1"}, calls
        answer, calls = ask('query($n: String) { todo { pet(note: $n) { __typename } } }', answers=one)
        assert "errors" not in answer and calls[0]["variables"] == {"v0": 1}, (answer, calls)
        # A role without the service's field has no join, and nothing is called.
        answer, calls = ask('{ todo { pet { __typename } } }', role="guest")
        assert "errors" in answer and not calls, answer
        # Beneath an action it is refused before the handler acts.
        answer, calls = ask('mutation { touch { todo { pet { __typename } } } }')
        assert answer["errors"][0]["message"] == "a remote join is not answered beneath an action" and not calls, (answer, calls)
        process.kill()
        process.wait()

        for broken in ({"source": "nothing"}, {"name": "id"}, {"remote_schema": "nothing"},
                       {"field": {"pet": {"arguments": {"id": "$nothing"}}}},
                       {"field": {"pet": {"arguments": {"id": "7"}}}},
                       {"field": {"pet": {"arguments": {"nothing": "$id"}}}},
                       {"field": {"nothing": {"arguments": {"id": "$id"}}}}, {"max_keys": 0}):
            joined(**broken)
            refused, _ = start()
            assert refused.wait(timeout=30) != 0, broken
    print("remote schemas passed: composed, forwarded, shaped, joined and failing alone")


if __name__ == "__main__":
    main()
