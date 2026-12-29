"""JSON nested as deep as PostgreSQL stores it, by every way in and out (0055):
each request is answered, the value comes back whole, and the server lives on.

    zig build && python3 test/http/deep_json_e2e.py
"""
import contextlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import threading
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "test/replay"), str(ROOT / "test/http")]
from auth_e2e import AUDIENCE, ISSUER, Shared  # noqa: E402
from replay import POSTGRES, bind, docker, free_port, http_ok, port, wait  # noqa: E402
from subscriptions_e2e import client  # noqa: E402

# Python's own parser gives up on these, so answers are compared as text.
LEVELS = 3000
DEEP = '{"a":' * LEVELS + "0" + "}" * LEVELS
INNER = DEEP[len('{"a":'):-1]
SDL = "scalar Json type Query { far(with: Json): Json }"
CALLS = []


class Service(BaseHTTPRequestHandler):
    """An action's handler, a remote schema, an event's receiver and a sign-in hook."""

    def log_message(self, *args):
        pass

    def do_POST(self):
        body = self.rfile.read(int(self.headers["content-length"])).decode()
        CALLS.append((self.path, body))
        field = "f0" if "f0" in body.partition('"variables"')[0] else "far"
        status, answer = {
            "/action": (200, '{"text":"done","body":%s}' % DEEP),
            "/refuse": (400, '{"message":"no","extensions":{"deep":%s}}' % DEEP),
            "/remote": (200, '{"data":{"%s":%s}}' % (field, DEEP)),
            "/event": (200, "{}"),
            "/hook": (200, '{"x-hasura-role":"user","deep":%s}' % DEEP),
        }[self.path]
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(answer)))
        self.end_headers()
        self.wfile.write(answer.encode())


def sent(path):
    return [body for called, body in list(CALLS) if called == path]


def metadata(service):
    taken = [{"name": "with", "type": "jsonb"}]
    action = {"output": "Answer", "url": service + "/action"}
    return {
        "version": 1, "tables": ["doc"], "pages": ["doc"],
        "roles": [{"name": "user", "select": [{"collection": "doc", "columns": ["id", "body"], "predicate": {}}]}],
        "endpoints": [{"name": "docs", "method": "GET", "path": "/api/v1/docs/{id}", "query": "query($id: Int!) { doc_by_pk(id: $id) { body } }"}],
        "action_types": [{"name": "Answer", "kind": "object", "fields": [{"name": "text", "type": "String!"}, {"name": "body", "type": "jsonb"}]}],
        "actions": [{**action, "name": "tell", "operation": "query", "arguments": taken},
                    {**action, "name": "refuse", "operation": "query", "url": service + "/refuse"},
                    {**action, "name": "later", "operation": "mutation", "kind": "asynchronous", "arguments": taken}],
        "remote_schemas": [{"name": "far", "url": service + "/remote", "sdl": SDL}],
        "remote_relationships": [{"source": "doc", "name": "far", "remote_schema": "far", "field": {"far": {"arguments": {"with": "$body"}}}}],
        "event_triggers": [{"name": "added", "table": "doc", "insert": {}, "url": service + "/event"}],
    }


def main():
    service = ThreadingHTTPServer(("127.0.0.1", 0), Service)
    threading.Thread(target=service.serve_forever, daemon=True).start()
    password, secret, key = secrets.token_hex(24), secrets.token_hex(32), secrets.token_hex(32)
    admin = {"X-Hasura-Admin-Secret": secret}
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        scope.callback(service.shutdown)
        directory = Path(temporary)
        db = docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + password, POSTGRES)
        scope.callback(docker, "rm", "-f", "-v", db)
        wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0, "PostgreSQL")

        def sql(text):
            subprocess.run(["docker", "exec", "-i", db, "psql", "-qAt", "-v", "ON_ERROR_STOP=1", "-U", "pggql"],
                           input=text, text=True, capture_output=True, check=True)

        # Another program's row: whoever reads it did not write it.
        sql(f"CREATE TABLE doc (id int PRIMARY KEY, body jsonb, plain json); INSERT INTO doc VALUES (1, '{DEEP}', '{DEEP}')")
        database_port = port(db, 5432)
        bind("pggql", "127.0.0.1", database_port, "pggql", password)
        declared, plain, targets = (directory / f"{name}.json" for name in ("metadata", "plain", "targets"))
        declared.write_text(json.dumps(metadata(f"http://127.0.0.1:{service.server_port}")))
        plain.write_text(json.dumps({"version": 1, "tables": ["doc"]}))
        targets.write_text(json.dumps({"main": {"host": "127.0.0.1", "port": int(database_port), "user": "pggql", "database": "pggql"}}))
        settings = {"PG_GQL_DB_PORT": database_port, "PG_GQL_DB_PASSWORD": password, "PG_GQL_ADMIN_SECRET": secret, "PGPASSWORD": password}

        def run(program, *args, **more):
            done = subprocess.run([str(ROOT / "zig-out/bin" / program), *map(str, args)], env={**settings, **more}, capture_output=True, text=True, timeout=60)
            assert done.returncode == 0, (args, done.stdout, done.stderr[-2000:])

        run("pg-gql-server", PG_GQL_METADATA_FILE=str(plain), PG_GQL_EXPORT_SCHEMA_FILE=str(directory / "catalog.json"))
        (directory / "migrations").mkdir()
        run("pg-gql", "event-triggers", declared, directory / "catalog.json", directory / "migrations", "0001_events")
        run("pg-gql", "migrate", ROOT / "test/fixtures/project.json", targets, directory / "migrations")

        @contextlib.contextmanager
        def serve(**more):
            listen, management = free_port(), free_port()
            log = directory / f"{listen}.log"
            with log.open("w") as sink:
                process = subprocess.Popen([str(ROOT / "zig-out/bin/pg-gql-server")], stdout=sink, stderr=sink, env={
                    **settings, "PG_GQL_METADATA_FILE": str(declared), "PG_GQL_LISTEN_PORT": listen, "PG_GQL_MANAGEMENT_PORT": management,
                    "PG_GQL_CURSOR_KEYS": key, "PG_GQL_SUBSCRIPTION_INTERVAL_MS": "100", **more})

            def alive(what):
                assert process.poll() is None, (what, log.read_text()[-3000:])

            def ask(path, body=None, headers=admin, at=listen):
                """The answer as text. `body` is the text of one."""
                asked = urllib.request.Request(f"http://127.0.0.1:{at}{path}", None if body is None else body.encode(), {"Content-Type": "application/json", **headers})
                try:
                    with urllib.request.urlopen(asked, timeout=20) as answer:
                        return answer.status, answer.read().decode()
                except urllib.error.HTTPError as error:
                    with error:
                        return error.code, error.read().decode()
                except OSError as error:
                    alive((path, (body or "")[:200]))
                    raise AssertionError((path, (body or "")[:200], error)) from error

            ask.port, ask.management, ask.alive = int(listen), management, alive
            try:
                wait(lambda: process.poll() is not None or http_ok(f"http://127.0.0.1:{listen}/readyz"), "server")
                alive("start")
                yield ask
                alive("end")
            finally:
                process.terminate()
                code = process.wait(timeout=20)
            text = log.read_text()
            assert code == 0 and "panic" not in text and "leaked" not in text, (code, text[-3000:])

        def document(query, variables="{}"):
            return '{"query":%s,"variables":%s}' % (json.dumps(query), variables)

        given, objects = '{"v":%s}' % DEEP, '{"o":[{"id":3,"body":%s},{"id":4,"plain":%s}]}' % (DEEP, DEEP)
        with serve(PG_GQL_JWT_HS256_KEY=key, PG_GQL_JWT_ISSUER=ISSUER, PG_GQL_JWT_AUDIENCE=AUDIENCE) as ask:
            for name, query, variables, wanted in (
                    # Read, whoever wrote it.
                    ("rows", "{ doc { body plain } }", "{}", [DEEP, DEEP]),
                    ("by key", "{ doc_by_pk(id: 1) { body } }", "{}", [DEEP]),
                    ("a part", '{ doc_by_pk(id: 1) { body(path: "$.a") } }', "{}", ['"body":%s}' % INNER]),
                    ("beside a count", "{ doc_aggregate { aggregate { count } nodes { body } } }", "{}", [DEEP]),
                    ("a page", "{ doc_page(first: 1) { items { body } nextCursor } }", "{}", [DEEP]),
                    ("kept", "query @cached { doc_by_pk(id: 1) { body } }", "{}", [DEEP]),
                    ("kept, again", "query @cached { doc_by_pk(id: 1) { body } }", "{}", [DEEP]),
                    # Compared with.
                    ("_eq", "query($v: jsonb) { doc(where: {body: {_eq: $v}}) { id } }", given, ['[{"id":1}]']),
                    ("_contains", "query($v: jsonb) { doc(where: {body: {_contains: $v}}) { id } }", given, ['[{"id":1}]']),
                    ("not used", "{ __typename }", given, ["query_root"]),
                    # Written.
                    ("insert", "mutation($v: jsonb) { insert_doc_one(object: {id: 2, body: $v}) { body } }", given, [DEEP]),
                    ("insert many", "mutation($o: [doc_insert_input!]!) { insert_doc(objects: $o) { returning { body plain } } }", objects, [DEEP, DEEP]),
                    ("_set", "mutation($v: jsonb) { update_doc_by_pk(pk_columns: {id: 4}, _set: {body: $v}) { body } }", given, [DEEP]),
                    ("_append", "mutation($v: jsonb) { update_doc_by_pk(pk_columns: {id: 4}, _append: {body: $v}) { body } }", given, [DEEP]),
                    # Another service's.
                    ("an action", "query($v: jsonb) { tell(with: $v) { text body } }", given, ['"text":"done"', DEEP]),
                    ("an action refused", "{ refuse { text } }", "{}", ['"message":"no"', DEEP]),
                    ("a remote field", "query($v: Json) { far(with: $v) }", given, ['"far":' + DEEP]),
                    ("a remote join", "{ doc_by_pk(id: 1) { body far } }", "{}", ['"body":' + DEEP, '"far":' + DEEP])):
                status, answer = ask("/v1/graphql", document(query, variables))
                at = 0
                for part in wanted:
                    at = answer.find(part, at) + 1
                    assert status == 200 and at, (name, status, answer[:300], answer[-300:])
                assert ('"errors"' in answer) == (name == "an action refused"), (name, answer[:300])
            # As it was given, to each service.
            for path, times in (("/action", 1), ("/remote", 2)):
                assert [body.count(DEEP) for body in sent(path)] == [1] * times, (path, [body[:200] for body in sent(path)])

            # What the database keeps and sends on: a row's event, and an action's call.
            wait(lambda: len(sent("/event")) == 3, "events")
            assert sorted(body.count(DEEP) for body in sent("/event")) == [1, 1, 1], [body[:200] for body in sent("/event")]
            status, answer = ask("/v1/graphql", document("mutation($v: jsonb) { later(with: $v) }", given))
            call = json.loads(answer)["data"]["later"]
            result = document('{ later(id: "%s") { output { text body } errors } }' % call)
            wait(lambda: DEEP in ask("/v1/graphql", result)[1], "the result of a call")
            assert len(sent("/action")) == 2 and DEEP in sent("/action")[1], sent("/action")[1][:200]

            # In a batch, as an endpoint and as a page.
            one = document("{ doc_by_pk(id: 1) { body } }")
            assert ask("/v1/graphql", f"[{one},{one}]")[1].count(DEEP) == 2
            for path in ("/api/v1/docs/1", "/api/v1/pages/doc?first=1&fields=body"):
                status, answer = ask(path)
                assert status == 200 and DEEP in answer, (path, status, answer[:300])

            # Held open.
            held = client(ask.port, admin)
            for query, variables in (("subscription { doc_by_pk(id: 1) { body } }", "{}"),
                                     ("subscription($v: jsonb) { doc(where: {body: {_eq: $v}}, order_by: {id: asc}, limit: 1) { body } }", given),
                                     ("subscription { doc_stream(batch_size: 1, cursor: {initial_value: {id: 0}}) { body } }", "{}")):
                held.socket.sendall(held.frame(1, ('{"id":"s","type":"subscribe","payload":%s}' % document(query, variables)).encode()))
                opcode, answer = held.raw()
                assert opcode == 1 and DEEP in answer.decode(), (query, opcode, answer[:300])
                held.send({"id": "s", "type": "complete"})
                ask.alive(query)
            held.socket.close()

            # A caller's token, and what administrators send.
            token = Shared("shared", key).token(deep="%")
            assert ask("/v1/graphql", one, {"Authorization": "Bearer " + token})[1].count(DEEP) == 1
            signer, nested = Shared("shared", key), json.loads("[" * 900 + "]" * 900)
            assert ask("/v1/graphql", one, {"Authorization": "Bearer " + signer.token(deep=nested)})[1].count(DEEP) == 1
            status, answer = ask("/explain", document("query($v: jsonb) { doc(where: {body: {_eq: $v}}) { id } }", given), at=ask.management)
            assert status == 200 and "SELECT" in answer, (status, answer[:300])
            active = json.loads(ask("/revision", at=ask.management)[1])["revision"]
            rule = '{"version":1,"tables":["doc"],"roles":[{"name":"user","select":[{"collection":"doc","columns":["id"],"predicate":%s}]}]}'
            deep_rule = rule % ('{"_not":' * LEVELS + "{}" + "}" * LEVELS)
            status, answer = ask("/revision", '{"expected":"%s","metadata":%s}' % (active, deep_rule), at=ask.management)
            assert status == 422 and "nests" in answer, (status, answer[:300])

        with serve(PG_GQL_AUTH_HOOK=f"http://127.0.0.1:{service.server_port}/hook", PG_GQL_AUTH_HOOK_MODE="POST") as ask:
            status, answer = ask("/v1/graphql", document("{ doc_by_pk(id: 1) { body } }"), {"X-Who": "me"})
            assert status == 200 and len(sent("/hook")) == 1, (status, answer[:300])
    print(f"deep JSON: {LEVELS} levels read, compared, written, sent on, answered and held open")


if __name__ == "__main__":
    main()
