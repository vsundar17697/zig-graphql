"""Event delivery and replay (G5.05): a crash after a send, an answer from a
worker that lost its lease, timeouts and exhausted retries, the operator's
routes, the least a runtime role needs, and tenants sharing a database.
`delivery_compare.py` checks the calls themselves against v2.

    zig build && python3 test/event/delivery_e2e.py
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
for directory in ("test", "test/replay"):
    sys.path.insert(0, str(ROOT / directory))
from bind import bind  # noqa: E402
import replay  # noqa: E402

BIN = ROOT / "zig-out/bin"
GOT = []
LOCK = threading.Lock()
# Path to what the receiver does: a status, or an Event it waits for first.
ANSWERS = {}


class Hook(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        with LOCK:
            GOT.append((self.path, {k.lower(): v for k, v in self.headers.items()}, body))
        status, data, after = 200, b"ok", ANSWERS.get(self.path)
        if isinstance(after, threading.Event):
            after.wait(30)
        elif after is not None:
            status, data = after
        try:
            self.send_response(status)
            self.send_header("content-length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        except OSError:
            pass


def sent(path):
    with LOCK:
        return [(headers, body) for p, headers, body in GOT if p == path]


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Hook)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    hook = f"http://127.0.0.1:{server.server_address[1]}"
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        scope.callback(server.shutdown)
        directory = Path(temporary)
        password = secrets.token_hex(16)
        db = replay.docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                           "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(replay.docker, "rm", "-f", "-v", db)
        replay.wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]
                                           ).returncode == 0, "database startup")
        db_port = replay.port(db, 5432)

        def psql(sql, database="app"):
            done = subprocess.run(["docker", "exec", "-i", db, "psql", "-qAt", "-v", "ON_ERROR_STOP=1", "-U", "pggql", "-d", database],
                                  input=sql, capture_output=True, text=True, timeout=60)
            assert done.returncode == 0, (sql, done.stderr)
            return done.stdout.strip()

        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        secret = secrets.token_hex(32)
        environment = dict(clean, PG_GQL_DB_PORT=db_port, PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app",
                           PG_GQL_ADMIN_SECRET=secret, PG_GQL_LISTEN_HOST="127.0.0.1", HOOK_TOKEN="from-env")
        psql("CREATE DATABASE app", "pggql")
        psql("CREATE TABLE todo (id serial PRIMARY KEY, title text NOT NULL);"
             f"CREATE ROLE runtime LOGIN PASSWORD '{password}'")
        # As the release that only captured left it: setup brings it up to date.
        psql("""CREATE SCHEMA pggql_control;
            CREATE TABLE pggql_control.event (
              id uuid PRIMARY KEY DEFAULT gen_random_uuid(), sequence bigint GENERATED ALWAYS AS IDENTITY,
              scope text NOT NULL, trigger_name text NOT NULL, table_schema text NOT NULL, table_name text NOT NULL,
              op text NOT NULL, old jsonb, new jsonb, session jsonb, created_at timestamptz NOT NULL DEFAULT now());
            INSERT INTO pggql_control.event (scope, trigger_name, table_schema, table_name, op, new)
              VALUES ('public', 'quick', 'public', 'todo', 'INSERT', '{"id": 0}')""")
        bind("app", "127.0.0.1", db_port, "pggql", password)
        targets = directory / "targets.json"
        targets.write_text(json.dumps({"main": {"host": "127.0.0.1", "port": int(db_port), "user": "pggql", "database": "app"}}))

        def trigger(name, **more):
            return dict({"name": name, "table": "todo", "insert": {}, "url": f"{hook}/{name}", "retry_interval_seconds": 1,
                         "headers": [{"name": "x-token", "value_from_env": "HOOK_TOKEN"}]}, **more)

        # `timeout_seconds` 1 makes a lease of 11.
        triggers = [trigger("quick", manual=True), trigger("slow", timeout_seconds=60), trigger("late", timeout_seconds=1, retries=1),
                    trigger("held", timeout_seconds=15), {"name": "kept", "table": "todo", "insert": {}},
                    {"name": "asked", "table": "todo", "manual": True, "url": f"{hook}/asked"}]
        metadata = directory / "metadata.json"
        metadata.write_text(json.dumps({"version": 1, "tables": ["todo"], "event_triggers": triggers}))

        def cli(*args):
            done = subprocess.run([str(a) for a in (BIN / "pg-gql", *args)], capture_output=True, text=True, timeout=60,
                                  env=dict(clean, PGPASSWORD=password))
            assert done.returncode == 0, (args, done.stdout, done.stderr[-1500:])

        catalog = directory / "catalog.json"
        plain = directory / "plain.json"
        plain.write_text(json.dumps({"version": 1, "tables": ["todo"]}))
        done = subprocess.run([BIN / "pg-gql-server"], env=dict(environment, PG_GQL_METADATA_FILE=str(plain),
                              PG_GQL_EXPORT_SCHEMA_FILE=str(catalog)), capture_output=True, timeout=60)
        assert done.returncode == 0, done.stderr
        migrations = directory / "migrations"
        migrations.mkdir()
        cli("event-triggers", metadata, catalog, migrations, "0001_events")
        cli("migrate", ROOT / "test/fixtures/project.json", targets, migrations)

        def start(env, file=metadata):
            port, management = replay.free_port(), replay.free_port()
            log = open(directory / f"server-{port}.log", "w+")
            scope.callback(log.close)
            process = subprocess.Popen([BIN / "pg-gql-server"], stdout=subprocess.DEVNULL, stderr=log, env=dict(
                env, PG_GQL_METADATA_FILE=str(file), PG_GQL_LISTEN_PORT=port, PG_GQL_MANAGEMENT_PORT=management))
            scope.callback(process.wait, timeout=30)
            scope.callback(process.kill)
            return process, management, log

        def serving(env, file=metadata):
            process, management, log = start(env, file)
            try:
                replay.wait(lambda: process.poll() is None and replay.http_ok(f"http://127.0.0.1:{management}/healthz"), "server")
            except RuntimeError:
                log.seek(0)
                raise AssertionError(log.read()[-2000:])

            def operator(path, body=None, status=200, given=secret):
                request = urllib.request.Request(f"http://127.0.0.1:{management}{path}",
                                                 data=None if body is None else json.dumps(body).encode(),
                                                 headers={"x-hasura-admin-secret": given} if given else {})
                try:
                    with urllib.request.urlopen(request, timeout=30) as response:
                        code, text = response.status, response.read()
                except urllib.error.HTTPError as refused:
                    code, text = refused.code, refused.read()
                assert code == status, (path, body, code, text)
                return json.loads(text)

            return process, operator

        def stop(process):
            process.kill()
            process.wait()

        # A runtime role is refused until it may record what it delivers.
        psql("""GRANT USAGE ON SCHEMA public, pggql_control TO runtime;
            GRANT SELECT, INSERT, UPDATE, DELETE ON todo TO runtime; GRANT USAGE ON SEQUENCE todo_id_seq TO runtime;
            GRANT SELECT ON ALL TABLES IN SCHEMA pggql_control TO runtime;""")
        environment["PG_GQL_DB_USER"] = "runtime"
        refused, _, log = start(environment)
        assert refused.wait(timeout=30) != 0
        log.seek(0)
        assert "EventStoreUnavailable" in log.read()
        psql("""GRANT INSERT, UPDATE, DELETE ON pggql_control.event TO runtime;
            GRANT INSERT ON pggql_control.event_invocation TO runtime;
            GRANT INSERT, UPDATE ON pggql_control.admin_audit TO runtime;""")
        missing = dict(environment)
        del missing["HOOK_TOKEN"]
        refused, _, log = start(missing)
        assert refused.wait(timeout=30) != 0
        log.seek(0)
        assert "MissingHookSecret" in log.read()

        def events(trigger, column="status"):
            return psql(f"SELECT {column} FROM pggql_control.event WHERE trigger_name = '{trigger}' ORDER BY sequence").splitlines()

        def insert(count=1):
            psql(f"INSERT INTO todo (title) SELECT 't' FROM generate_series(1, {count})")

        def clear():
            psql("DELETE FROM pggql_control.event")
            with LOCK:
                GOT.clear()

        # A crash after the send: whether the receiver acted is not known, so
        # the event is sent again, under the ID it was first sent with.
        ANSWERS["/late"] = (200, b"ok")
        held = ANSWERS["/held"] = threading.Event()
        ANSWERS["/slow"] = (200, b"ok")
        process, operator = serving(environment)
        # What was captured before the upgrade is sent after it.
        replay.wait(lambda: sent("/quick") and sent("/quick")[0][1]["event"]["data"]["new"] == {"id": 0}, "the older event")
        clear()
        insert()
        replay.wait(lambda: sent("/held"), "the held send")
        stop(process)
        held.set()
        assert events("held") == ["sending"]
        ANSWERS["/held"] = (200, b"ok")
        process, operator = serving(environment)
        replay.wait(lambda: events("held") == ["delivered"], "redelivery after the lease lapses")
        calls = sent("/held")
        assert len(calls) == 2 and calls[0][1]["id"] == calls[1][1]["id"], calls
        assert calls[1][1]["delivery_info"]["current_retry"] == 0 and events("held", "lost") == ["1"], calls
        assert calls[0][0]["x-token"] == "from-env" and calls[0][0]["idempotency-key"] == calls[0][1]["id"], calls[0]
        # One with nowhere to go is kept, and the others are not held up by it.
        replay.wait(lambda: events("quick") == ["delivered"], "the quick event")
        assert events("kept") == ["pending"]

        # An answer from a worker whose lease has passed on changes nothing.
        clear()
        held = ANSWERS["/held"] = threading.Event()
        insert()
        replay.wait(lambda: sent("/held"), "the held send")
        psql("UPDATE pggql_control.event SET lease = gen_random_uuid() WHERE trigger_name = 'held'")
        event = events("held", "id")[0]
        operator(f"/events/{event}/redeliver", {}, status=409)
        held.set()
        replay.wait(lambda: psql(f"SELECT count(*) FROM pggql_control.event_invocation WHERE event_id = '{event}'") == "1",
                    "the late answer")
        assert events("held") == ["sending"] and events("held", "tries") == ["0"]
        ANSWERS["/held"] = (200, b"ok")
        psql(f"UPDATE pggql_control.event SET claimed_until = now() - interval '1 second' WHERE id = '{event}'")
        replay.wait(lambda: events("held") == ["delivered"], "the next holder")
        assert len(sent("/held")) == 2

        # One that stops its worker every time is given up on.
        psql(f"UPDATE pggql_control.event SET status = 'sending', lease = gen_random_uuid(), lost = 4, "
             f"claimed_until = now() - interval '1 second' WHERE id = '{event}'")
        replay.wait(lambda: events("held") == ["error"], "giving up")

        # No answer in time: retried, then an error, with the same ID.
        clear()
        ANSWERS["/late"] = threading.Event()
        insert()
        replay.wait(lambda: events("late") == ["error"], "retries running out")
        calls = sent("/late")
        assert [b["delivery_info"]["current_retry"] for _, b in calls] == [0, 1] and calls[0][1]["id"] == calls[1][1]["id"], calls
        found = operator(f"/events/{events('late', 'id')[0]}")
        assert [(i["http_status"], i["response"]) for i in found["invocations"]] == [(None, "OutboundTimeout")] * 2, found
        ANSWERS.pop("/late").set()

        # A slow receiver holds its own few, not everyone's.
        clear()
        slow = ANSWERS["/slow"] = threading.Event()
        insert(40)
        replay.wait(lambda: events("quick").count("delivered") == 40, "the quick ones")
        # The eight workers take their events at their own pace; wait for all of them, then see no ninth.
        replay.wait(lambda: len(sent("/slow")) >= 8, "the slow receiver's workers")
        assert len(sent("/slow")) == 8 and events("slow").count("delivered") == 0
        slow.set()
        replay.wait(lambda: events("slow").count("delivered") == 40, "the slow ones")

        # An answer is kept only as far as it is useful, and only as text.
        clear()
        ANSWERS["/quick"] = (200, "é".encode() * 5000)
        insert()
        replay.wait(lambda: events("quick") == ["delivered"], "delivery")
        event = events("quick", "id")[0]
        assert operator(f"/events/{event}")["invocations"][0]["response"] == "é" * 2048
        ANSWERS["/quick"] = (500, b"\xff\x00")
        operator(f"/events/{event}/redeliver", {})
        replay.wait(lambda: events("quick") == ["error"], "the refusal")
        assert operator(f"/events/{event}")["invocations"][0]["response"] == "2 bytes that are not text"
        del ANSWERS["/quick"]

        # The operator's routes.
        operator("/events", status=401, given=None)
        operator("/events", status=401, given="wrong")
        operator("/events", {}, status=405)
        operator("/events/invoke", {"trigger": "slow", "payload": 1}, status=400)
        operator("/events/invoke", {"trigger": "nothing", "payload": 1}, status=404)
        operator("/events/invoke", {"trigger": "quick"}, status=400)
        invoked = operator("/events/invoke", {"trigger": "quick", "payload": "text"})["event_id"]
        replay.wait(lambda: sent("/quick")[-1][1]["id"] == invoked, "the manual call")
        assert sent("/quick")[-1][1]["event"] == {"data": {"old": None, "new": "text"}, "op": "MANUAL",
                                                  "session_variables": {"x-hasura-role": "admin"}, "trace_context": None}
        # One with no operation records nothing and is only ever invoked.
        assert not sent("/asked")
        asked = operator("/events/invoke", {"trigger": "asked", "payload": [1]})["event_id"]
        replay.wait(lambda: sent("/asked") and sent("/asked")[0][1]["id"] == asked, "the invoked-only call")
        for path in ("/events/nothing", "/events/00000000-0000-0000-0000-000000000000", "/events/invoke/x"):
            operator(path, status=404)
        operator("/events?limit=501", status=400)
        operator("/events?other=1", status=400)
        operator("/events/prune", {"older_than_seconds": 0, "status": ["sending"]}, status=400)
        operator("/events/prune", {"older_than_seconds": 0, "limit": 0}, status=400)
        operator("/events/prune", {}, status=400)

        def total():
            return {(c["trigger_name"], c["status"]): c["events"] for c in operator("/events?limit=1")["counts"]}

        replay.wait(lambda: all(status != "pending" and status != "sending" for name, status in total() if name != "kept"), "quiet")
        before = total()
        assert operator("/events/prune", {"older_than_seconds": 3600}) == {"removed": 0}
        assert operator("/events/prune", {"older_than_seconds": 0, "trigger": "quick", "limit": 1}) == {"removed": 1}
        operator("/events/prune", {"older_than_seconds": 0})
        assert set(total()) == {("kept", "pending")} and total()[("kept", "pending")] == before[("kept", "pending")]
        assert psql("SELECT count(*) FROM pggql_control.event_invocation") == "0"
        assert operator("/events/prune", {"older_than_seconds": 0, "status": ["pending"], "trigger": "kept"})["removed"] > 0
        assert total() == {}
        stop(process)

        # `retention_hours` removes what is finished and older, and nothing else.
        retained = directory / "retained.json"
        retained.write_text(json.dumps({"version": 1, "tables": ["todo"], "event_triggers": [
            dict(t, retention_hours=2) if t["name"] in ("quick", "kept") else t for t in triggers]}))
        clear()
        process, operator = serving(dict(environment, PG_GQL_EVENT_CLEANUP_SECONDS="1"), retained)
        insert(2)
        replay.wait(lambda: events("quick") == events("slow") == ["delivered"] * 2, "delivered")
        psql("UPDATE pggql_control.event SET created_at = now() - interval '3 hours' WHERE sequence IN "
             "(SELECT min(sequence) FROM pggql_control.event GROUP BY trigger_name)")
        replay.wait(lambda: events("quick") == ["delivered"], "the old delivered event removed")
        time.sleep(2.5)
        # A pending event is never removed, however old, nor another trigger's.
        assert events("quick") == ["delivered"] and events("kept") == ["pending"] * 2 and events("slow") == ["delivered"] * 2
        stop(process)

        # Tenants sharing a database: each instance sends, shows and replays
        # only its own schema's events.
        clear()
        psql("CREATE DATABASE tenants", "pggql")
        manifest = {"project": "shop", "isolation": "schema", "tenants": [
            {"id": name, "target": "db", "epoch": 1, "schema": name} for name in ("north", "south")],
            "members": [{"issuer": "i", "subject": "s", "tenant": "north", "roles": ["user"]}]}
        declared = directory / "tenancy.json"
        declared.write_text(json.dumps(manifest))
        shared = directory / "shared.json"
        shared.write_text(json.dumps({"db": {"host": "127.0.0.1", "port": int(db_port), "user": "pggql", "database": "tenants"}}))
        cli("setup", declared, shared)
        releases = directory / "tenant_migrations"
        releases.mkdir()
        (releases / "0001_todo.sql").write_text("CREATE TABLE todo (id serial PRIMARY KEY, title text NOT NULL);\n")
        only = directory / "tenant_metadata.json"
        only.write_text(json.dumps({"version": 1, "tables": ["todo"], "event_triggers": [trigger("quick", manual=True)]}))
        cli("event-triggers", only, catalog, releases, "0002_events")
        cli("migrate", declared, shared, releases)
        psql("INSERT INTO north.todo (title) VALUES ('n'); INSERT INTO south.todo (title) VALUES ('s')", "tenants")
        del environment["PG_GQL_DB_USER"]
        served = directory / "north.json"
        served.write_text(json.dumps(dict(manifest, serves="north")))
        process, operator = serving(dict(environment, PG_GQL_DB_NAME="tenants", PG_GQL_TENANCY_PATH=str(served),
                                         PG_GQL_JWT_HS256_KEY=secrets.token_hex(32), PG_GQL_JWT_ISSUER="i",
                                         PG_GQL_JWT_AUDIENCE="a"), only)
        state = lambda scope_: psql(f"SELECT status FROM pggql_control.event WHERE scope = '{scope_}'", "tenants")
        replay.wait(lambda: state("north") == "delivered", "north's event")
        time.sleep(2)
        assert state("south") == "pending" and [b["table"]["schema"] for _, b in sent("/quick")] == ["north"]
        other = psql("SELECT id FROM pggql_control.event WHERE scope = 'south'", "tenants")
        operator(f"/events/{other}", status=404)
        operator(f"/events/{other}/redeliver", {}, status=404)
        assert operator("/events")["counts"][0]["events"] == 1 and len(operator("/events")["events"]) == 1
        assert operator("/events/prune", {"older_than_seconds": 0, "status": ["pending", "delivered", "error"]}) == {"removed": 1}
        assert state("south") == "pending"
        invoked = operator("/events/invoke", {"trigger": "quick", "payload": 1})["event_id"]
        replay.wait(lambda: state("north") == "delivered", "north's manual event")
        assert sent("/quick")[-1][1]["id"] == invoked and sent("/quick")[-1][1]["table"]["schema"] == "north"
        stop(process)
    print("event delivery passed: crashes, lost leases, timeouts, operator routes and tenants")


if __name__ == "__main__":
    main()
