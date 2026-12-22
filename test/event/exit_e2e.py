"""The G5 exit: one application whose writes are joined to another service and
recorded as events. A failed join is said to be after the commit, a refused
write leaves nothing, and a server killed after a delivery sends it again under
the ID by which the receiver applies it once.

    zig build && python3 test/event/exit_e2e.py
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
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test", "test/replay"):
    sys.path.insert(0, str(ROOT / directory))
from bind import bind  # noqa: E402
import replay  # noqa: E402

BIN = ROOT / "zig-out/bin"
SDL = "type Query { stock(id: Int): Int }"
# The receiver's own store: one effect for each event ID, however often sent.
RECEIVED, APPLIED, ASKED = [], {}, []
DOWN = threading.Event()
HELD = threading.Event()
RELEASE = threading.Event()


class Services(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        status, answer = 200, {}
        if self.path == "/stock":
            ASKED.append(body)
            status, answer = (500, {}) if DOWN.is_set() else (200, {"data": {k: 7 for k in ("stock", "f0", "f1", "f2")}})
        else:
            RECEIVED.append(self.headers["idempotency-key"])
            APPLIED.setdefault(body["id"], body["event"]["data"]["new"]["title"])
            # The effect is made and the answer not yet given.
            if body["event"]["data"]["new"]["title"] == "crash" and not HELD.is_set():
                HELD.set()
                RELEASE.wait(30)
        data = json.dumps(answer).encode()
        try:
            self.send_response(status)
            self.send_header("content-length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        except OSError:
            pass


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Services)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    services = f"http://127.0.0.1:{server.server_address[1]}"
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        scope.callback(server.shutdown)
        directory = Path(temporary)
        password, secret = secrets.token_hex(16), secrets.token_hex(32)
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
        environment = dict(clean, PG_GQL_DB_PORT=db_port, PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app",
                           PG_GQL_ADMIN_SECRET=secret, PG_GQL_LISTEN_HOST="127.0.0.1")
        psql("CREATE DATABASE app", "pggql")
        psql("CREATE TABLE todo (id int PRIMARY KEY, title text NOT NULL)")
        bind("app", "127.0.0.1", db_port, "pggql", password)
        targets = directory / "targets.json"
        targets.write_text(json.dumps({"main": {"host": "127.0.0.1", "port": int(db_port), "user": "pggql", "database": "app"}}))
        metadata = directory / "metadata.json"
        metadata.write_text(json.dumps({
            "version": 1, "tables": ["todo"],
            "remote_schemas": [{"name": "stock", "url": services + "/stock", "sdl": SDL}],
            "remote_relationships": [{"source": "todo", "name": "stock", "remote_schema": "stock",
                                      "field": {"stock": {"arguments": {"id": "$id"}}}}],
            "event_triggers": [{"name": "added", "table": "todo", "insert": {}, "url": services + "/events",
                                "timeout_seconds": 2, "retries": 3, "retry_interval_seconds": 1}]}))

        def run(*args, **more):
            done = subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=60,
                                  env=dict(environment, PGPASSWORD=password, **more))
            assert done.returncode == 0, done.stdout + done.stderr[-1500:]

        catalog = directory / "catalog.json"
        plain = directory / "plain.json"
        plain.write_text(json.dumps({"version": 1, "tables": ["todo"]}))
        run(BIN / "pg-gql-server", PG_GQL_METADATA_FILE=str(plain), PG_GQL_EXPORT_SCHEMA_FILE=str(catalog))
        (directory / "migrations").mkdir()
        run(BIN / "pg-gql", "event-triggers", metadata, catalog, directory / "migrations", "0001_events")
        run(BIN / "pg-gql", "migrate", ROOT / "test/fixtures/project.json", targets, directory / "migrations")

        def start():
            port = replay.free_port()
            log = open(directory / f"server-{port}.log", "w+")
            scope.callback(log.close)
            process = subprocess.Popen([BIN / "pg-gql-server"], stdout=subprocess.DEVNULL, stderr=log, env=dict(
                environment, PG_GQL_METADATA_FILE=str(metadata), PG_GQL_LISTEN_PORT=port))
            scope.callback(process.wait, timeout=30)
            scope.callback(process.kill)
            replay.wait(lambda: process.poll() is None and replay.http_ok(f"http://127.0.0.1:{port}/readyz"), "server")

            def ask(query):
                return replay.post(f"http://127.0.0.1:{port}/v1/graphql", {"query": query},
                                   {"x-hasura-admin-secret": secret})["body"]

            return process, ask

        def add(ask, key, title):
            return ask('mutation { insert_todo(objects: [{id: %d, title: "%s"}]) { returning { id stock } } }' % (key, title))

        def statuses():
            return psql("SELECT status FROM pggql_control.event ORDER BY sequence").splitlines()

        process, ask = start()
        assert add(ask, 1, "a") == {"data": {"insert_todo": {"returning": [{"id": 1, "stock": 7}]}}}
        replay.wait(lambda: statuses() == ["delivered"], "the first event")

        # A refused write records nothing and asks nothing of the service.
        calls = len(ASKED)
        assert add(ask, 1, "again")["errors"] and len(ASKED) == calls and len(statuses()) == 1

        # The service is down: the write stands, the answer says so, and its
        # event is recorded and delivered all the same.
        DOWN.set()
        answer = add(ask, 2, "b")
        DOWN.clear()
        failure = answer["errors"][0]
        assert failure["extensions"]["committed"] is True and "committed" in failure["message"], answer
        assert answer["data"] == {"insert_todo": {"returning": [{"id": 2, "stock": None}]}}, answer
        assert psql("SELECT count(*) FROM todo") == "2"
        replay.wait(lambda: statuses() == ["delivered"] * 2, "the second event")

        # Killed after the receiver acted: sent again, applied once.
        add(ask, 3, "crash")
        assert HELD.wait(30)
        process.kill()
        process.wait()
        RELEASE.set()
        process, ask = start()
        replay.wait(lambda: statuses() == ["delivered"] * 3, "redelivery")
        assert len(RECEIVED) == 4 and RECEIVED[2] == RECEIVED[3], RECEIVED
        assert sorted(APPLIED.values()) == ["a", "b", "crash"] and len(APPLIED) == 3, APPLIED
    print("G5 exit passed: joins, events, a partial failure and duplicate-safe recovery in one application")


if __name__ == "__main__":
    main()
