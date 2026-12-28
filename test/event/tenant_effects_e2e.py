"""Tenant effects (G5.06): whose an event, an action or a joined call is, and
what a failover, a disabled, removed or replaced tenant and a moved endpoint do
to what is still to be sent.

    zig build && python3 test/event/tenant_effects_e2e.py
"""
import contextlib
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
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test", "test/replay", "test/cli"):
    sys.path.insert(0, str(ROOT / directory))
from tenant_isolation_e2e import token  # noqa: E402
import replay  # noqa: E402

BIN = ROOT / "zig-out/bin"
GOT = []
LOCK = threading.Lock()
FAILING = set()
SDL = "type Query { pet(id: Int): String }"


class Hook(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        with LOCK:
            GOT.append((self.path, [(k.lower(), v) for k, v in self.headers.items()], body))
        status, answer = 500 if self.path in FAILING else 200, {}
        if self.path in ("/handler", "/later"):
            answer = {"ok": True}
        elif self.path == "/pets":
            answer = {"data": {name: "Rex" for name in ("pet", "f0", "f1")}}
        data = json.dumps(answer).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def sent(path):
    with LOCK:
        return [(headers, body) for p, headers, body in GOT if p == path]


def named(headers, name):
    return [v for k, v in headers if k == name]


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Hook)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    hook = f"http://127.0.0.1:{server.server_address[1]}"
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        scope.callback(server.shutdown)
        directory = Path(temporary)
        password, secret, key = secrets.token_hex(16), secrets.token_hex(32), secrets.token_hex(32)
        db = replay.docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                           "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(replay.docker, "rm", "-f", "-v", db)
        replay.wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]
                                           ).returncode == 0, "database startup")
        db_port = replay.port(db, 5432)

        def psql(sql, database="tenants", role=None):
            user = ["-U", "pggql", "-d", database] if role is None else ["-d", f"postgresql://{role}:{role}@127.0.0.1/{database}"]
            done = subprocess.run(["docker", "exec", "-i", db, "psql", "-qAt", "-v", "ON_ERROR_STOP=1", *user],
                                  input=sql, capture_output=True, text=True, timeout=60)
            assert done.returncode == 0, (sql, done.stderr)
            return done.stdout.strip()

        psql("CREATE DATABASE app", "pggql")
        psql("CREATE DATABASE tenants", "pggql")
        psql("CREATE TABLE todo (id serial PRIMARY KEY, title text NOT NULL)", "app")
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        base = dict(clean, PG_GQL_DB_PORT=db_port, PG_GQL_DB_PASSWORD=password, PG_GQL_ADMIN_SECRET=secret,
                    PG_GQL_LISTEN_HOST="127.0.0.1", PG_GQL_JWT_HS256_KEY=key, PG_GQL_JWT_ISSUER="i", PG_GQL_JWT_AUDIENCE="a")

        def manifest(serves, *tenants):
            declared = [dict({"target": "db", "epoch": 1}, **tenant) for tenant in tenants]
            path = directory / f"manifest-{secrets.token_hex(4)}.json"
            path.write_text(json.dumps({
                "project": "shop", "isolation": "schema", "serves": serves, "tenants": declared,
                "members": [{"issuer": "i", "subject": t["id"] + "-user", "tenant": t["id"], "roles": ["member"]} for t in declared]}))
            return path

        north = {"id": "north", "schema": "north"}
        south = {"id": "south", "schema": "south"}
        targets = directory / "targets.json"
        targets.write_text(json.dumps({"db": {"host": "127.0.0.1", "port": int(db_port), "user": "pggql", "database": "tenants"}}))

        def cli(*args, fails=None):
            done = subprocess.run([str(a) for a in (BIN / "pg-gql", *args)], capture_output=True, text=True, timeout=60,
                                  env=dict(clean, PGPASSWORD=password))
            report = json.loads(done.stdout)
            assert (done.returncode != 0 and report.get("error") == fails) if fails else done.returncode == 0, \
                (args, report, done.stderr[-1500:])

        def declared(url):
            path = directory / f"metadata-{secrets.token_hex(4)}.json"
            path.write_text(json.dumps({
                "version": 1, "tables": ["todo"],
                "event_triggers": [{"name": "added", "table": "todo", "insert": {}, "url": url, "manual": True,
                                    "retries": 50, "retry_interval_seconds": 1}],
                "action_types": [{"name": "Done", "kind": "object", "fields": [{"name": "ok", "type": "Boolean!"}]}],
                "actions": [{"name": "touch", "operation": "mutation", "output": "Done", "url": hook + "/handler",
                             "forward_client_headers": True, "roles": ["member"]},
                            {"name": "later", "operation": "mutation", "kind": "asynchronous", "output": "Done",
                             "url": hook + "/later", "roles": ["member"]}],
                "remote_schemas": [{"name": "pets", "url": hook + "/pets", "sdl": SDL, "forward_client_headers": True,
                                    "roles": [{"role": "member", "sdl": SDL}]}],
                "remote_relationships": [{"source": "todo", "name": "pet", "remote_schema": "pets",
                                          "field": {"pet": {"arguments": {"id": "$id"}}}}],
                "roles": [{"name": "member", "select": [{"collection": "todo", "columns": ["id", "title"], "predicate": {},
                                                         "insert_columns": ["title"]}]}]}))
            return path

        metadata = declared(hook + "/events")
        catalog = directory / "catalog.json"
        plain = directory / "plain.json"
        plain.write_text(json.dumps({"version": 1, "tables": ["todo"]}))
        done = subprocess.run([BIN / "pg-gql-server"], env=dict(clean, PG_GQL_DB_PORT=db_port, PG_GQL_DB_PASSWORD=password,
                              PG_GQL_DB_NAME="app", PG_GQL_METADATA_FILE=str(plain), PG_GQL_EXPORT_SCHEMA_FILE=str(catalog)),
                              capture_output=True, timeout=60)
        # `app` was never set up, so only the catalog is asked of it.
        assert done.returncode == 0, done.stderr
        first = manifest("", north, south)
        cli("setup", first, targets)
        releases = directory / "migrations"
        releases.mkdir()
        (releases / "0001_todo.sql").write_text("CREATE TABLE todo (id serial PRIMARY KEY, title text NOT NULL);\n")
        cli("event-triggers", metadata, catalog, releases, "0002_events")
        cli("migrate", first, targets, releases)

        def serve(tenancy, file=metadata):
            port, management = replay.free_port(), replay.free_port()
            log = open(directory / f"server-{port}.log", "w+")
            scope.callback(log.close)
            process = subprocess.Popen([BIN / "pg-gql-server"], stdout=subprocess.DEVNULL, stderr=log, env=dict(
                base, PG_GQL_DB_NAME="tenants", PG_GQL_METADATA_FILE=str(file), PG_GQL_TENANCY_PATH=str(tenancy),
                PG_GQL_LISTEN_PORT=port, PG_GQL_MANAGEMENT_PORT=management))
            scope.callback(process.wait, timeout=30)
            scope.callback(process.kill)
            try:
                replay.wait(lambda: process.poll() is None and replay.http_ok(f"http://127.0.0.1:{management}/healthz"), "server")
            except RuntimeError:
                log.seek(0)
                raise AssertionError(log.read()[-2000:])

            def call(url, body=None, headers=None, status=200):
                request = urllib.request.Request(url, data=None if body is None else json.dumps(body).encode(), headers=headers or {})
                try:
                    with urllib.request.urlopen(request, timeout=30) as response:
                        code, text = response.status, response.read()
                except urllib.error.HTTPError as refused:
                    code, text = refused.code, refused.read()
                assert code == status, (url, body, code, text)
                return json.loads(text)

            def operator(path, body=None, status=200):
                return call(f"http://127.0.0.1:{management}{path}", body, {"x-hasura-admin-secret": secret}, status)

            def ask(tenant, query, **claims):
                answer = call(f"http://127.0.0.1:{port}/v1/graphql", {"query": query},
                              dict({"authorization": "Bearer " + token(key, tenant), "content-type": "application/json"}, **claims))
                assert not answer.get("errors"), answer
                return answer["data"]

            def stop():
                process.kill()
                process.wait()

            return ask, operator, stop

        def events(column="status", tenant="north"):
            return psql(f"SELECT {column} FROM pggql_control.event WHERE tenant = '{tenant}' ORDER BY sequence").splitlines()

        def stored(column):
            return psql(f"SELECT {column} FROM pggql_control.action_call ORDER BY created_at").splitlines()

        def queued(action="later"):
            psql("INSERT INTO pggql_control.action_call (action, role, session, payload, scope, tenant) "
                 f"VALUES ('{action}', 'member', '{{}}', '{{}}', 'north', 'north')")

        def insert(schema="north"):
            psql(f"INSERT INTO {schema}.todo (title) VALUES ('x')")

        def quiet(path, seconds=2.5):
            before = len(sent(path))
            time.sleep(seconds)
            assert len(sent(path)) == before, sent(path)[before:]

        # Every call a tenant's instance makes names the tenant, in the server's
        # words: what a caller says of itself is not passed on.
        ask, operator, stop = serve(manifest("north", north, south))
        forged = {"x-pggql-tenant": "south", "x-hasura-tenant-id": "south", "x-hasura-user-id": "1", "x-trace": "kept"}
        ask("north", 'mutation { insert_todo(objects: [{title: "a"}]) { affected_rows } }', **forged)
        assert ask("north", "mutation { touch { ok } }", **forged) == {"touch": {"ok": True}}
        assert ask("north", "{ pet(id: 1) }", **forged) == {"pet": "Rex"}
        assert ask("north", "{ todo { id pet } }", **forged)["todo"][0]["pet"] == "Rex"
        replay.wait(lambda: events() == ["delivered"], "north's event")
        for path, count in (("/events", 1), ("/handler", 1), ("/pets", 2)):
            calls = sent(path)
            assert len(calls) == count, (path, calls)
            for headers, _ in calls:
                assert named(headers, "x-pggql-tenant") == ["north"], (path, headers)
                assert not [k for k, _ in headers if k.startswith("x-hasura-")], (path, headers)
        assert named(sent("/handler")[0][0], "x-trace") == ["kept"]
        assert sent("/handler")[0][1]["session_variables"]["x-hasura-tenant-id"] == "north"
        assert sent("/events")[0][1]["event"]["session_variables"]["x-hasura-tenant-id"] == "north"
        # An asynchronous action's call is its tenant's: stored, sent and read
        # as that tenant alone.
        first_call = ask("north", "mutation { later }")["later"]
        answered = f'{{ later(id: "{first_call}") {{ output {{ ok }} errors }} }}'
        replay.wait(lambda: ask("north", answered)["later"]["output"] == {"ok": True}, "north's call")
        assert [named(h, "x-pggql-tenant") for h, _ in sent("/later")] == [["north"]], sent("/later")
        assert stored("scope || '/' || tenant") == ["north/north"]
        other = serve(manifest("south", north, south))
        assert other[0]("south", answered) == {"later": None}
        other[2]()
        insert("south")
        quiet("/events")
        assert events(tenant="south") == ["pending"]

        # A failover: setup records the new epoch, and the old instance stops
        # sending, showing and taking events, though it still runs.
        moved = dict(north, epoch=2)
        cli("setup", manifest("", moved, south), targets)
        insert()
        quiet("/events")
        assert events() == ["delivered", "pending"]
        waiting = events("id")[1]
        assert operator("/events")["events"] == []
        operator(f"/events/{waiting}", status=404)
        operator(f"/events/{waiting}/redeliver", {}, status=404)
        operator("/events/invoke", {"trigger": "added", "payload": 1}, status=409)
        assert operator("/events/prune", {"older_than_seconds": 0, "status": ["pending", "delivered"]}) == {"removed": 0}
        # Nor does it call a handler.
        before = len(sent("/handler"))
        try:
            ask("north", "mutation { touch { ok } }")
            raise AssertionError("a stale instance called the handler")
        except AssertionError as error:
            assert "tenant-unavailable" in str(error), error
        assert len(sent("/handler")) == before
        # Nor store a call, send one, or show one.
        try:
            ask("north", "mutation { later }")
            raise AssertionError("a stale instance stored a call")
        except AssertionError as error:
            assert "a stale instance stored" not in str(error), error
        assert ask("north", answered) == {"later": None}
        queued()
        quiet("/later")
        assert stored("status")[-1] == "pending"
        cli("setup", manifest("", north, south), targets, fails="StalePlacement")
        stop()
        ask, operator, stop = serve(manifest("north", moved, south))
        replay.wait(lambda: events() == ["delivered", "delivered"], "the event after failover")
        assert sent("/events")[-1][1]["id"] == waiting
        replay.wait(lambda: stored("status")[-1] == "done", "the queued call after failover")

        # A disabled tenant's events wait.
        cli("setup", manifest("", dict(moved, state="disabled"), south), targets)
        insert()
        quiet("/events")
        assert events()[-1] == "pending"
        queued()
        quiet("/later")
        assert stored("status")[-1] == "pending"
        cli("setup", manifest("", moved, south), targets)
        replay.wait(lambda: stored("status")[-1] == "done", "the call after enabling")
        replay.wait(lambda: events()[-1] == "delivered", "the tenant enabled again")

        # A moved endpoint gets what is still to be sent, and each attempt says
        # where it went.
        FAILING.add("/events")
        insert()
        replay.wait(lambda: events("tries")[-1] != "0", "a failed attempt")
        stop()
        ask, operator, stop = serve(manifest("north", moved, south), declared(hook + "/moved"))
        replay.wait(lambda: events()[-1] == "delivered", "the moved endpoint")
        event = events("id")[-1]
        urls = [i["url"] for i in operator(f"/events/{event}")["invocations"]]
        assert urls[0] == hook + "/moved" and urls[-1] == hook + "/events", urls
        assert sent("/moved")[-1][1]["id"] == event

        # A tenant removed, and its schema given to another: what was still to
        # be sent is never sent, to anyone.
        FAILING.add("/moved")
        insert()
        replay.wait(lambda: events("tries")[-1] != "0", "a failed attempt")
        unsent = events("id")[-1]
        queued("undeclared")
        west = {"id": "west", "schema": "north", "epoch": 1}
        cli("setup", manifest("", west, south), targets)
        FAILING.clear()
        assert events()[-1] == "error"
        assert psql(f"SELECT response FROM pggql_control.event_invocation WHERE event_id = '{unsent}' ORDER BY id DESC LIMIT 1") \
            == "the tenant was removed"
        assert psql("SELECT status || ' ' || (errors ->> 'error') FROM pggql_control.action_call WHERE action = 'undeclared'") \
            == "error the tenant was removed"
        insert()
        quiet("/moved")
        assert events(tenant="west") == ["pending"]
        stop()
        ask, operator, stop = serve(manifest("west", west, south), declared(hook + "/west"))
        replay.wait(lambda: events(tenant="west") == ["delivered"], "the new tenant's event")
        assert [named(h, "x-pggql-tenant") for h, _ in sent("/west")] == [["west"]], sent("/west")
        operator(f"/events/{unsent}", status=404)
        operator(f"/events/{unsent}/redeliver", {}, status=404)
        # The schema's new tenant does not read the old one's calls.
        assert ask("west", answered) == {"later": None}
        stop()

        # The database keeps a tenant's role to its own schema's events.
        psql("""CREATE ROLE south_app LOGIN PASSWORD 'south_app';
            GRANT USAGE ON SCHEMA south, pggql_control TO south_app;
            GRANT SELECT, UPDATE, DELETE ON pggql_control.event TO south_app;
            GRANT SELECT ON pggql_control.event_invocation, pggql_control.action_call TO south_app;""")
        assert psql("SELECT count(*) FROM pggql_control.action_call", role="south_app") == "0"
        assert psql("SELECT DISTINCT scope FROM pggql_control.event", role="south_app") == "south"
        assert psql("SELECT count(*) FROM pggql_control.event_invocation", role="south_app") == "0"
        assert psql("WITH gone AS (DELETE FROM pggql_control.event RETURNING scope) SELECT DISTINCT scope FROM gone",
                    role="south_app") == "south"
        assert psql("SELECT count(*) > 0 FROM pggql_control.event") == "t"
    print("tenant effects passed: named calls, failover, disabled and removed tenants, a moved endpoint")


if __name__ == "__main__":
    main()
