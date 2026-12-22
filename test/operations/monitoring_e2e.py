"""What operators see (G6.02): errors inside 200s, pool wait, event backlog and
lag, lost traces and sampling. Every metric the shipped alert rules and
dashboard read is one the server serves. alerts_e2e.py evaluates the rules.

    zig build && python3 test/operations/monitoring_e2e.py
"""
import contextlib
import json
import os
from pathlib import Path
import re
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
SPANS, DOWN = [], threading.Event()


class Receiver(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        if self.path == "/v1/traces":
            for resource in body["resourceSpans"]:
                for scoped in resource["scopeSpans"]:
                    SPANS.extend(s for s in scoped["spans"] if s["name"] == "request")
        self.send_response(500 if self.path == "/events" and DOWN.is_set() else 200)
        self.send_header("content-length", "0")
        self.end_headers()


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Receiver)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    receiver = f"http://127.0.0.1:{server.server_address[1]}"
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
        command = ["docker", "exec", "-i", db, "psql", "-qAt", "-v", "ON_ERROR_STOP=1", "-U", "pggql", "-d"]

        def psql(sql, database="app"):
            done = subprocess.run([*command, database], input=sql, capture_output=True, text=True, timeout=60)
            assert done.returncode == 0, (sql, done.stderr)
            return done.stdout.strip()

        replay.wait(lambda: subprocess.run([*command, "pggql", "-c", "CREATE DATABASE app"], capture_output=True).returncode == 0,
                    "database")
        psql("CREATE TABLE todo (id int PRIMARY KEY)")
        bind("app", "127.0.0.1", db_port, "pggql", password)
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        environment = dict(clean, PG_GQL_DB_PORT=db_port, PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app",
                           PG_GQL_ADMIN_SECRET=secret, PG_GQL_LISTEN_HOST="127.0.0.1")
        metadata = directory / "metadata.json"
        trigger = {"table": "todo", "insert": {}, "url": receiver + "/events", "retries": 1, "retry_interval_seconds": 1}
        metadata.write_text(json.dumps({"version": 1, "tables": ["todo"], "event_triggers": [
            dict(trigger, name="added"), dict(trigger, name="quiet", insert=None, delete={})]}))
        targets = directory / "targets.json"
        targets.write_text(json.dumps({"main": {"host": "127.0.0.1", "port": int(db_port), "user": "pggql", "database": "app"}}))

        def run(*args, **more):
            done = subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=60,
                                  env=dict(environment, PGPASSWORD=password, **more))
            assert done.returncode == 0, done.stdout + done.stderr[-1500:]

        catalog, plain = directory / "catalog.json", directory / "plain.json"
        plain.write_text(json.dumps({"version": 1, "tables": ["todo"]}))
        run(BIN / "pg-gql-server", PG_GQL_METADATA_FILE=str(plain), PG_GQL_EXPORT_SCHEMA_FILE=str(catalog))
        (directory / "migrations").mkdir()
        run(BIN / "pg-gql", "event-triggers", metadata, catalog, directory / "migrations", "0001_events")
        run(BIN / "pg-gql", "migrate", ROOT / "test/fixtures/project.json", targets, directory / "migrations")

        def serve(fails=False, **more):
            port, management = replay.free_port(), replay.free_port()
            log = open(directory / f"server-{port}.log", "w+")
            scope.callback(log.close)
            process = subprocess.Popen([BIN / "pg-gql-server"], stdout=subprocess.DEVNULL, stderr=log, env=dict(
                environment, PG_GQL_METADATA_FILE=str(metadata), PG_GQL_LISTEN_PORT=port,
                PG_GQL_MANAGEMENT_PORT=management, PG_GQL_OTLP_ENDPOINT=receiver + "/v1/traces", **more))
            scope.callback(process.wait, timeout=30)
            scope.callback(process.kill)
            if fails:
                assert process.wait(timeout=30) != 0
                log.seek(0)
                return log.read()
            replay.wait(lambda: process.poll() is None and replay.http_ok(f"http://127.0.0.1:{management}/readyz"), "server")

            def ask(query):
                return replay.post(f"http://127.0.0.1:{port}/v1/graphql", {"query": query},
                                   {"x-hasura-admin-secret": secret})["body"]

            def metrics():
                with urllib.request.urlopen(f"http://127.0.0.1:{management}/metrics", timeout=20) as answer:
                    return dict(line.rsplit(" ", 1) for line in answer.read().decode().splitlines() if not line.startswith("#"))

            def stop():
                process.terminate()
                process.wait(timeout=30)

            return ask, metrics, stop

        for refused in ("2", "-0.1", "half"):
            assert "InvalidTraceSample" in serve(fails=True, PG_GQL_TRACE_SAMPLE=refused)

        ask, metrics, stop = serve(PG_GQL_TRACE_SAMPLE="0")
        served = metrics()
        assert served["pg_gql_event_backlog_readable"] == "1"
        for name in ("added", "quiet"):
            assert served[f'pg_gql_events{{trigger="{name}",status="pending"}}'] == "0", served

        # An error answered 200, and nothing but errors sampled.
        assert ask("{ todo { id } }")["data"] == {"todo": []}
        assert ask("{ todo { missing } }")["errors"]
        replay.wait(lambda: SPANS, "the failed request's trace")
        time.sleep(1)
        assert [s["status"]["code"] for s in SPANS] == [2], SPANS
        assert float(metrics()['pg_gql_response_errors_total{route="graphql"}']) == 1

        # A receiver that is down: a backlog that ages, then events given up on.
        DOWN.set()
        ask("mutation { insert_todo(objects: [{id: 1}]) { affected_rows } }")
        replay.wait(lambda: metrics()['pg_gql_events{trigger="added",status="error"}'] == "1", "the event given up on")
        assert float(metrics()['pg_gql_event_lag_seconds{trigger="added"}']) == 0
        psql("INSERT INTO pggql_control.event (scope, trigger_name, table_schema, table_name, op, new, due_at, created_at) "
             "VALUES ('public', 'added', 'public', 'todo', 'INSERT', '{}', now() + interval '1 hour', now() - interval '10 minutes')")
        served = metrics()
        assert served['pg_gql_events{trigger="added",status="pending"}'] == "1", served
        assert float(served['pg_gql_event_lag_seconds{trigger="added"}']) >= 600
        assert served['pg_gql_events{trigger="quiet",status="error"}'] == "0"

        # Every metric a rule or panel reads is served.
        names = {re.sub(r"\{.*", "", key) for key in served}
        read = set()
        for file in ("alerts.yml", "dashboard.json"):
            read |= set(re.findall(r"\bpg_gql_\w+", (ROOT / "deploy/monitoring" / file).read_text()))
        assert not read - names, read - names
        stop()

        # A backlog that cannot be read says so and the scrape still answers.
        ask, metrics, stop = serve()
        holder = subprocess.Popen([*command, "app"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        holder.stdin.write("BEGIN; LOCK TABLE pggql_control.event IN ACCESS EXCLUSIVE MODE; SELECT 'held';\n")
        holder.stdin.flush()
        assert holder.stdout.readline().strip() == "held"
        began = time.monotonic()
        served = metrics()
        assert served["pg_gql_event_backlog_readable"] == "0" and time.monotonic() - began < 8
        assert not any(key.startswith("pg_gql_events{") for key in served)
        holder.stdin.close()
        holder.wait(timeout=30)
        assert metrics()["pg_gql_event_backlog_readable"] == "1"
        SPANS.clear()
        ask("{ todo { id } }")
        replay.wait(lambda: SPANS, "a sampled trace")
        stop()
    print("monitoring passed: errors inside 200s, backlog, lag, sampling and the rules' metrics")


if __name__ == "__main__":
    main()
