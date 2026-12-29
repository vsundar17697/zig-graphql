"""API controls (G3.10). An imported allow list answers as v2 does with
enforcement on. Role allow lists, introspection policy and depth, node, batch
and rate limits, which v2's open-source build does not enforce, are checked
against pg-gql alone.

    zig build && python3 test/permission/controls_e2e.py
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
for directory in ("test/replay", "test/query", "test/permission"):
    sys.path.insert(0, str(ROOT / directory))
import replay  # noqa: E402
import permission_compare  # noqa: E402
from query_compare import same  # noqa: E402

SEED = """
CREATE VIEW slow AS SELECT 1 AS id, pg_sleep(2)::text AS waited;
CREATE TABLE shelf (id int PRIMARY KEY);
CREATE TABLE item (id int PRIMARY KEY, shelf_id int NOT NULL REFERENCES shelf(id), name text);
INSERT INTO shelf VALUES (1);
INSERT INTO item VALUES (1, 1, 'a'), (2, 1, 'b');
"""
ALL = "query All { item(order_by: {id: asc}) { id name } }"
BY_KEY = "query One($id: Int!) { item_by_pk(id: $id) { ...parts } } fragment parts on item { id }"


def configure(_, admin):
    source = {"source": "default"}

    def call(kind, **args):
        admin({"type": kind, "args": args})

    for table in ("shelf", "item"):
        call("pg_track_table", table=table, **source)
    for role in ("reader", "other"):
        call("pg_create_select_permission", table="item", role=role,
             permission={"columns": ["id", "name"], "filter": {}}, **source)
    call("create_query_collection", name="listed", definition={"queries": [
        {"name": "all", "query": ALL}, {"name": "one", "query": BY_KEY}]})
    call("add_collection_to_allowlist", collection="listed", scope={"global": True})


def compare():
    replay.FLAGS["HASURA_GRAPHQL_ENABLE_ALLOWLIST"] = "true"
    cases = []
    for name, query, role, variables in (
            ("exact", ALL, "reader", None),
            ("layout", "query All{item(order_by:{id:asc}){id,name}}", "reader", None),
            ("typename added", "query All { item(order_by: {id: asc}) { __typename id name } }", "reader", None),
            ("another name", "query Other { item(order_by: {id: asc}) { id name } }", "reader", None),
            ("anonymous", "{ item(order_by: {id: asc}) { id name } }", "reader", None),
            ("field order", "query All { item(order_by: {id: asc}) { name id } }", "reader", None),
            ("alias", "query All { item(order_by: {id: asc}) { x: id name } }", "reader", None),
            ("fewer fields", "query All { item(order_by: {id: asc}) { id } }", "reader", None),
            ("fragment", BY_KEY, "reader", {"id": 1}),
            ("fragment inlined", "query One($id: Int!) { item_by_pk(id: $id) { id } }", "reader", {"id": 1}),
            ("second role", ALL, "other", None),
            ("bare typename", "{ __typename }", "reader", None),
            ("unlisted introspection", "{ __schema { queryType { name } } }", "reader", None),
            ("administrator", "{ item(order_by: {id: asc}) { name } }", None, None)):
        case = {"name": name, "query": query, **({"headers": {"x-hasura-role": role}} if role else {})}
        cases.append({**case, **({"variables": variables} if variables else {})})
    observed = replay.run_engines(cases, None, SEED, configure, permission_compare.prepare)
    def answer(body):
        # v2 names a path on every error; pg-gql's request errors do not.
        for error in body.get("errors", []):
            error.get("extensions", {}).pop("path", None)
        return body

    failed = [name for name, result in observed.items()
              if not same(answer(result["hasura"]["body"]), answer(result["zig"]["body"]))]
    for name in failed:
        print(name, observed[name]["hasura"]["body"], observed[name]["zig"]["body"], sep="\n  ")
    assert not failed, failed
    print(f"{len(cases)} allow list cases match v2")


def grant(*columns):
    return [{"collection": "shelf", "columns": ["id"], "predicate": {}},
            {"collection": "item", "columns": list(columns), "predicate": {}, "relationships": ["shelf"]}]


ROLES = [{"name": name, "select": grant("id", "shelf_id", "name")} for name in ("open", "bounded", "rated", "blind")]
SLOW = "{ slow { id waited } }"
SLOWED = [{"name": name, "select": [*grant("id", "shelf_id", "name"),
                                    {"collection": "slow", "columns": ["id", "waited"], "predicate": {}}]}
          for name in ("open", "hurried", "patient")]
LIMITED = {"version": 1, "tables": ["shelf", "item", "slow"], "roles": ROLES[1:] + SLOWED,
           "introspection_disabled": ["blind"],
           "limits": {"global": {"depth": 3, "nodes": 8, "batch": 3},
                      "roles": {"bounded": {"depth": 2}, "rated": {"requests_per_minute": 3},
                                "hurried": {"timeout_seconds": 1}, "patient": {"timeout_seconds": 20}}}}
# Budgets of their own for each user and each address, and v2's node count.
KEYED = {"version": 1, "tables": ["shelf", "item"],
         "roles": [{"name": name, "select": grant("id", "shelf_id", "name")} for name in ("keyed", "addressed", "counted")],
         "limits": {"roles": {"keyed": {"requests_per_minute": 2, "rate_key": ["X-Hasura-User-Id"]},
                              "addressed": {"requests_per_minute": 2, "rate_key": ["ip"]},
                              "counted": {"objects": 2}}}}
PLAIN, SHELVES, UNLISTED = "{ item { id } }", "query S { shelf { id } }", "{ item { shelf_id } }"
LISTED = {"version": 1, "tables": ["shelf", "item"], "roles": ROLES,
          "allowlist": [{"query": PLAIN}, {"query": SHELVES, "roles": ["open"]}],
          "persisted": [PLAIN, UNLISTED],
          "endpoints": [{"name": "listed", "method": "GET", "path": "/api/v1/listed", "query": PLAIN},
                        {"name": "unlisted", "method": "GET", "path": "/api/v1/unlisted", "query": UNLISTED}]}


def send(url, headers, body=None):
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(url, data, {"Content-Type": "application/json", **headers})
    try:
        with urllib.request.urlopen(request, timeout=15) as response:
            return response.status, json.loads(response.read())
    except urllib.error.HTTPError as error:
        with error:
            return error.code, json.loads(error.read())


@contextlib.contextmanager
def server(environment, metadata, directory, refusal=None):
    path = Path(directory) / "metadata.json"
    path.write_text(json.dumps(metadata))
    port, log = replay.free_port(), Path(directory) / "server.log"
    env = dict(environment, PG_GQL_METADATA_FILE=str(path), PG_GQL_LISTEN_PORT=port)
    with log.open("w") as sink:
        process = subprocess.Popen([str(ROOT / "zig-out/bin/pg-gql-server")], env=env,
                                   stdout=subprocess.DEVNULL, stderr=sink)
    try:
        url = f"http://127.0.0.1:{port}"
        replay.wait(lambda: process.poll() is not None or replay.http_ok(url + "/readyz"), "server")
        if refusal:
            assert process.poll() is not None and refusal in log.read_text(), log.read_text()[-800:]
        else:
            assert process.poll() is None, log.read_text()[-800:]
        yield url
    finally:
        process.terminate()
        process.wait(timeout=10)


def controls():
    password, secret = secrets.token_hex(32), secrets.token_hex(32)
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        db = replay.docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                           "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(replay.docker, "rm", "-f", "-v", db)
        replay.wait(lambda: subprocess.run(
            ["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0,
            "database startup")
        subprocess.run(["docker", "exec", "-i", db, "psql", "-q", "-v", "ON_ERROR_STOP=1", "-U", "pggql"],
                       input=SEED, text=True, check=True, stdout=subprocess.DEVNULL)
        replay.bind("pggql", "127.0.0.1", replay.port(db, 5432), "pggql", password)
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        environment = dict(clean, PG_GQL_DB_PORT=replay.port(db, 5432), PG_GQL_DB_PASSWORD=password,
                           PG_GQL_DB_NAME="pggql", PG_GQL_LISTEN_HOST="127.0.0.1", PG_GQL_ADMIN_SECRET=secret)

        def asked(url, role, body, **extra):
            headers = {"x-hasura-admin-secret": secret, **({"x-hasura-role": role} if role else {}), **extra}
            return send(url + "/v1/graphql", headers, body)

        def refused(url, role, query, expected):
            status, body = asked(url, role, {"query": query})
            assert "data" not in body and expected in json.dumps(body), (role, query, status, body)

        def runs(url, role, query):
            status, body = asked(url, role, {"query": query})
            assert status == 200 and "errors" not in body, (role, query, status, body)

        deep = "{ item { shelf { id } } }"
        aliases = lambda count: "{ " + " ".join(f"a{n}: item {{ id }}" for n in range(count)) + " }"
        with server(environment, LIMITED, directory) as url:
            runs(url, "open", deep)
            refused(url, "bounded", deep, "deeper than")
            runs(url, "bounded", PLAIN)
            runs(url, None, deep)
            runs(url, "open", aliases(4))
            refused(url, "open", aliases(5), "more fields")
            # The role's own depth leaves the global node limit in force.
            refused(url, "bounded", aliases(5), "more fields")
            refused(url, "open", "{ a: item { ...f } b: item { ...f } c: item { ...f } } "
                    "fragment f on item { id name }", "more fields")
            status, body = asked(url, "open", [{"query": PLAIN}] * 3)
            assert status == 200 and len(body) == 3, body
            status, body = asked(url, "open", [{"query": PLAIN}] * 4)
            assert status == 400 and "a batch holds 1 to 3" in json.dumps(body), body
            assert len(asked(url, None, [{"query": PLAIN}] * 4)[1]) == 4
            for query in ("{ __schema { queryType { name } } }", '{ __type(name: "item") { name } }'):
                refused(url, "blind", query, "introspection is disabled")
                runs(url, "open", query)
            runs(url, "blind", "{ __typename }")
            # A role's time limit stops the statement; the next request is served.
            status, body = asked(url, "hurried", {"query": SLOW})
            assert body["data"] is None and body["errors"][0]["extensions"]["code"] == "deadline-exceeded", (status, body)
            runs(url, "hurried", PLAIN)
            runs(url, "open", SLOW)
            runs(url, "patient", SLOW)
            statuses = [asked(url, "rated", {"query": PLAIN})[0] for _ in range(10)]
            # A minute boundary may pass once inside the run.
            assert statuses[:3] == [200] * 3 and 429 in statuses and statuses.count(200) <= 6, statuses
            for _ in range(5):
                runs(url, None, PLAIN)
                runs(url, "open", PLAIN)
            print("limits and introspection policy passed")

        with server(environment, LISTED, directory) as url:
            runs(url, "open", PLAIN)
            runs(url, "open", SHELVES)
            runs(url, "bounded", PLAIN)
            refused(url, "bounded", SHELVES, "query is not allowed")
            refused(url, "open", UNLISTED, "query is not allowed")
            runs(url, None, UNLISTED)

            def by_hash(text):
                extensions = {"persistedQuery": {"version": 1, "sha256Hash": hashlib.sha256(text.encode()).hexdigest()}}
                return asked(url, "open", {"extensions": extensions})[1]

            assert "data" in by_hash(PLAIN)
            assert "query is not allowed" in json.dumps(by_hash(UNLISTED))
            assert "PersistedQueryNotFound" in json.dumps(by_hash("{ item { name } }"))
            headers = {"x-hasura-admin-secret": secret, "x-hasura-role": "open"}
            assert send(url + "/api/v1/listed", headers)[0] == 200
            status, body = send(url + "/api/v1/unlisted", headers)
            assert status == 400 and "query_not_allowed" in json.dumps(body), (status, body)
            print("allow lists passed")

        def psql(statement):
            return subprocess.run(["docker", "exec", "-i", db, "psql", "-qAt", "-v", "ON_ERROR_STOP=1", "-U", "pggql"],
                                  input=statement, text=True, check=True, capture_output=True).stdout

        psql("INSERT INTO pggql_control.rate VALUES ('', '', 'gone', 1, 1)")
        with server(dict(environment, PG_GQL_CLIENT_IP_HEADER="x-forwarded-for"), KEYED, directory) as url:
            def spent(role, **headers):
                """Whether this caller has no budget left, having asked past it."""
                return 429 in [asked(url, role, {"query": PLAIN}, **headers)[0] for _ in range(5)]

            def allowed(role, **headers):
                return asked(url, role, {"query": PLAIN}, **headers)[0] == 200

            one, two = {"x-hasura-user-id": "1"}, {"x-hasura-user-id": "2"}
            assert spent("keyed", **one)
            assert allowed("keyed", **two), "each user has a budget of their own"
            # Those who send no value share one.
            assert spent("keyed") and allowed("keyed", **two)
            # The proxy appends the caller's address, so only the last entry counts.
            assert spent("addressed", **{"x-forwarded-for": "10.9.9.9, 10.0.0.1"})
            assert spent("addressed", **{"x-forwarded-for": "10.8.8.8, 10.0.0.1"})
            assert allowed("addressed", **{"x-forwarded-for": "10.0.0.2"}), "each address has a budget of its own"
            assert psql("SELECT count(*) FROM pggql_control.rate WHERE role = 'gone'").strip() == "0"
            stored = psql("SELECT role FROM pggql_control.rate")
            assert "10.0.0" not in stored, "no address is stored"

            runs(url, "counted", "{ item { id name shelf_id shelf { id } } }")
            runs(url, "counted", "{ a: item { id } b: item { id } }")
            refused(url, "counted", "{ a: item { id } b: item { id } c: item { id } }", "more objects")
            refused(url, "counted", "{ item { shelf { id } } x: item { id } }", "more objects")

        # Without the setting the header is the caller's to write: the connection counts.
        with server(environment, KEYED, directory) as url:
            psql("DELETE FROM pggql_control.rate")
            taken = [asked(url, "addressed", {"query": PLAIN}, **{"x-forwarded-for": f"10.1.0.{n}"})[0] for n in range(6)]
            assert 429 in taken, taken

        # Dead counters are removed, so a keyed budget needs DELETE.
        psql("CREATE ROLE counting LOGIN PASSWORD '" + password + "'; GRANT SELECT ON shelf, item TO counting; "
             "GRANT USAGE ON SCHEMA pggql_control TO counting; GRANT SELECT, INSERT, UPDATE ON pggql_control.rate TO counting")
        with server(dict(environment, PG_GQL_DB_USER="counting"), KEYED, directory, refusal="RateStoreUnavailable"):
            pass

        mistaken = dict(LIMITED, introspection_disabled=["nobody"])
        with server(environment, mistaken, directory, refusal="InvalidApiControls"):
            pass


if __name__ == "__main__":
    compare()
    controls()
    print("API controls passed")
