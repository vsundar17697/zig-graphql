"""Every shipped alert fires in a real Prometheus (G6.02).

The rules run unmodified over running servers: nothing is alerting while all is
well, each fault raises its alert on the server that has it, Grafana loads the
dashboard and every panel's query answers with data, and pruning the event log
(its retention) clears the event alerts. The rules' waits are real, so this takes
about seven minutes. HOLD=<file> keeps everything up, and prints where Grafana
is, until that file is removed.

    zig build && python3 test/operations/alerts_e2e.py
"""
import base64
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
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test", "test/replay"):
    sys.path.insert(0, str(ROOT / directory))
from bind import bind  # noqa: E402
import replay  # noqa: E402

BIN = ROOT / "zig-out/bin"
PROMETHEUS = "prom/prometheus@sha256:edf14390f821ce04e6544c7e32624348af1e366f896774009b22ca626f8fc6e7"
GRAFANA = "grafana/grafana@sha256:29478ca8425f05ea44b0ddb1499d8fa856dcdbe272bf0ca2a225645d9436b1f9"
# Docker Desktop and OrbStack reach the host's loopback by this name; a Linux
# engine shares the host's network instead.
LINUX = sys.platform == "linux"
HOST = "127.0.0.1" if LINUX else "host.docker.internal"
DOWN, TRACES_DOWN = threading.Event(), threading.Event()


class Receiver(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        self.rfile.read(int(self.headers["content-length"]))
        broken = TRACES_DOWN if self.path == "/v1/traces" else DOWN
        self.send_response(500 if broken.is_set() else 200)
        self.send_header("content-length", "0")
        self.end_headers()


def until(check, what, seconds):
    end, seen = time.monotonic() + seconds, None
    while time.monotonic() < end:
        done, seen = check()
        if done:
            return
        time.sleep(2)
    raise AssertionError(f"{what} after {seconds} s: {seen}")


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
        psql("CREATE DATABASE stuck", "pggql")
        psql("CREATE TABLE todo (id int PRIMARY KEY); CREATE VIEW slow AS SELECT 1 AS id FROM pg_sleep(0.3)")
        psql("CREATE TABLE todo (id int PRIMARY KEY)", "stuck")
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        environment = dict(clean, PG_GQL_DB_PORT=db_port, PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app",
                           PG_GQL_ADMIN_SECRET=secret, PG_GQL_LISTEN_HOST="127.0.0.1")

        def file(name, content):
            path = directory / name
            path.write_text(json.dumps(content))
            return path

        def run(*args, **more):
            done = subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=60,
                                  env=dict(environment, PGPASSWORD=password, **more))
            assert done.returncode == 0, done.stdout + done.stderr[-1500:]

        plain = file("plain.json", {"version": 1, "tables": ["todo"]})
        events = file("events.json", {"version": 1, "tables": ["todo"], "event_triggers": [{
            "name": "added", "table": "todo", "insert": {}, "url": receiver + "/events",
            "retries": 0, "retry_interval_seconds": 1}]})
        slow = file("slow.json", {"version": 1, "tables": ["slow"]})
        limited = file("limited.json", {
            "version": 1, "tables": ["todo"],
            "roles": [{"name": "rated", "select": [{"collection": "todo", "columns": ["id"], "predicate": {}}]}],
            "limits": {"roles": {"rated": {"requests_per_minute": 1000}}}})

        catalog = directory / "catalog.json"
        for database in ("app", "stuck"):
            bind(database, "127.0.0.1", db_port, "pggql", password)
            run(BIN / "pg-gql-server", PG_GQL_METADATA_FILE=str(plain), PG_GQL_DB_NAME=database,
                PG_GQL_EXPORT_SCHEMA_FILE=str(catalog))
            migrations = directory / database
            migrations.mkdir()
            run(BIN / "pg-gql", "event-triggers", events, catalog, migrations, "0001_events")
            targets = file(f"{database}-targets.json", {"main": {
                "host": "127.0.0.1", "port": int(db_port), "user": "pggql", "database": database}})
            run(BIN / "pg-gql", "migrate", ROOT / "test/fixtures/project.json", targets, migrations)

        servers = {}

        def serve(name, metadata, **more):
            port, management = replay.free_port(), replay.free_port()
            log = open(directory / f"server-{name}.log", "w+")
            scope.callback(log.close)
            process = subprocess.Popen([BIN / "pg-gql-server"], stdout=subprocess.DEVNULL, stderr=log, env=dict(
                environment, PG_GQL_METADATA_FILE=str(metadata), PG_GQL_LISTEN_PORT=port,
                PG_GQL_MANAGEMENT_PORT=management, **more))
            scope.callback(process.wait, timeout=30)
            scope.callback(process.kill)
            replay.wait(lambda: process.poll() is None and replay.http_ok(f"http://127.0.0.1:{management}/readyz"), name)

            def ask(query, role=None):
                headers = {"x-hasura-admin-secret": secret, **({"x-hasura-role": role} if role else {})}
                return replay.post(f"http://127.0.0.1:{port}/v1/graphql", {"query": query}, headers)

            servers[name] = {"management": management, "process": process, "instance": f"{HOST}:{management}"}
            return ask

        well = serve("well", plain)
        main_ = serve("main", events, PG_GQL_OTLP_ENDPOINT=receiver + "/v1/traces")
        pool = serve("pool", slow, PG_GQL_POOL_SIZE="1")
        stuck = serve("stuck", events, PG_GQL_DB_NAME="stuck")
        limits = serve("limits", limited)
        serve("gone", plain)
        instance = {name: s["instance"] for name, s in servers.items()}
        named = {address: name for name, address in instance.items()}

        config = directory / "prometheus"
        config.mkdir()
        directory.chmod(0o755)
        config.chmod(0o755)
        (config / "alerts.yml").write_text((ROOT / "deploy/monitoring/alerts.yml").read_text())
        (config / "prometheus.yml").write_text(json.dumps({
            "global": {"scrape_interval": "5s", "evaluation_interval": "5s"},
            "rule_files": ["/etc/prometheus/alerts.yml"],
            "scrape_configs": [{"job_name": "pg-gql", "static_configs": [{"targets": list(instance.values())}]}]}))
        arguments = ["--config.file=/etc/prometheus/prometheus.yml", "--storage.tsdb.path=/prometheus"]
        if LINUX:
            prometheus_port = replay.free_port()
            network = ["--network", "host"]
            arguments.append("--web.listen-address=127.0.0.1:" + prometheus_port)
        else:
            network = ["-p", "127.0.0.1::9090"]
        prometheus = replay.docker("run", "-d", *network, "-v", f"{config}:/etc/prometheus:ro", PROMETHEUS, *arguments)
        scope.callback(replay.docker, "rm", "-f", "-v", prometheus)
        if not LINUX:
            prometheus_port = replay.port(prometheus, 9090)
        base = f"http://127.0.0.1:{prometheus_port}"

        def api(path):
            with urllib.request.urlopen(base + path, timeout=10) as answer:
                return json.loads(answer.read())["data"]

        def alerts():
            return {(a["labels"]["alertname"], named[a["labels"]["instance"]], a["state"]) for a in api("/api/v1/alerts")["alerts"]}

        def firing():
            return {(name, where) for name, where, state in alerts() if state == "firing"}

        def up():
            targets = api("/api/v1/targets")["activeTargets"]
            return (len(targets) == len(instance) and all(t["health"] == "up" for t in targets),
                    [(t["scrapeUrl"], t["health"], t["lastError"]) for t in targets])

        replay.wait(lambda: replay.http_ok(base + "/-/ready"), "prometheus")
        until(up, "the servers being scraped", 60)

        stop = threading.Event()
        scope.callback(stop.set)

        def traffic(call, pause):
            def loop():
                while not stop.is_set():
                    with contextlib.suppress(Exception):
                        call()
                    stop.wait(pause)
            threading.Thread(target=loop, daemon=True).start()

        traffic(lambda: well("{ todo { id } }"), 0.5)
        faulty = threading.Event()
        traffic(lambda: main_("{ todo { missing } }" if faulty.is_set() else "{ todo { id } }"), 0.5)
        traffic(lambda: stuck("{ todo { id } }"), 1)
        traffic(lambda: limits("{ todo { id } }", "rated"), 1)

        # All well: not even a pending alert.
        time.sleep(30)
        assert alerts() == set(), alerts()

        # One fault on each server.
        faulty.set()
        TRACES_DOWN.set()
        DOWN.set()
        assert not main_("mutation { insert_todo(objects: [{id: 1}]) { affected_rows } }")["body"].get("errors")
        psql("INSERT INTO pggql_control.event (scope, trigger_name, table_schema, table_name, op, new, due_at, created_at) "
             "VALUES ('public', 'added', 'public', 'todo', 'INSERT', '{}', now() + interval '1 hour', now() - interval '10 minutes')")
        for _ in range(4):
            traffic(lambda: pool("{ slow { id } }"), 0)
        locks = []
        for database, table in (("app", "pggql_control.rate"), ("stuck", "pggql_control.event")):
            holder = subprocess.Popen([*command, database], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
            scope.callback(holder.kill)
            holder.stdin.write(f"BEGIN; LOCK TABLE {table} IN ACCESS EXCLUSIVE MODE; SELECT 'held';\n")
            holder.stdin.flush()
            assert holder.stdout.readline().strip() == "held"
            locks.append(holder)
        servers["gone"]["process"].terminate()
        began = time.monotonic()

        expected = {("PgGqlErrorsInResponses", "main"), ("PgGqlPoolWait", "pool"), ("PgGqlEventsLagging", "main"),
                    ("PgGqlEventsFailed", "main"), ("PgGqlEventBacklogUnreadable", "stuck"),
                    ("PgGqlTraceExportFailing", "main"), ("PgGqlRateLimiterUnavailable", "limits"), ("PgGqlDown", "gone")}
        rules = {r["name"] for group in api("/api/v1/rules")["groups"] for r in group["rules"]}
        assert rules == {name for name, _ in expected}, ("a rule is not exercised", rules)
        fired = {}

        def all_fired():
            for alert in firing():
                fired.setdefault(alert, round(time.monotonic() - began))
            return expected <= set(fired), sorted(expected - set(fired))

        until(all_fired, "alerts not firing", 540)
        assert not [a for a in fired if a[1] == "well"], fired
        for alert in sorted(fired):
            print(f"  {alert[0]} on {alert[1]} after {fired[alert]} s")

        # Grafana loads the dashboard and each panel's query answers with data.
        dashboard = json.loads((ROOT / "deploy/monitoring/dashboard.json").read_text())
        queries = [(p["title"], t) for p in dashboard["panels"] for t in p.get("targets", [])]
        assert len(queries) == len(dashboard["panels"]) > 0
        for sub in ("provisioning/datasources", "provisioning/dashboards", "dashboards"):
            (directory / "grafana" / sub).mkdir(parents=True)
        (directory / "grafana/provisioning/datasources/prometheus.yaml").write_text(json.dumps({
            "apiVersion": 1, "datasources": [{"name": "Prometheus", "type": "prometheus", "uid": "prom", "access": "proxy",
                                              "isDefault": True, "url": f"http://{HOST}:{prometheus_port}"}]}))
        (directory / "grafana/provisioning/dashboards/pg-gql.yaml").write_text(json.dumps({
            "apiVersion": 1, "providers": [{"name": "pg-gql", "type": "file", "options": {"path": "/var/lib/grafana/dashboards"}}]}))
        (directory / "grafana/dashboards/dashboard.json").write_text((ROOT / "deploy/monitoring/dashboard.json").read_text())
        for path in (directory / "grafana").rglob("*"):
            path.chmod(0o755 if path.is_dir() else 0o644)
        (directory / "grafana").chmod(0o755)
        look = secrets.token_hex(8)
        settings = ["-e", "GF_SECURITY_ADMIN_PASSWORD=" + look, "-e", "GF_AUTH_ANONYMOUS_ENABLED=true",
                    "-e", "GF_AUTH_ANONYMOUS_ORG_ROLE=Viewer", "-e", "GF_ANALYTICS_REPORTING_ENABLED=false",
                    "-e", "GF_ANALYTICS_CHECK_FOR_UPDATES=false"]
        if LINUX:
            grafana_port = replay.free_port()
            where = ["--network", "host", "-e", "GF_SERVER_HTTP_ADDR=127.0.0.1", "-e", "GF_SERVER_HTTP_PORT=" + grafana_port]
        else:
            where = ["-p", "127.0.0.1::3000"]
        grafana = replay.docker("run", "-d", *where, *settings, "-v", f"{directory / 'grafana/provisioning'}:/etc/grafana/provisioning:ro",
                                "-v", f"{directory / 'grafana/dashboards'}:/var/lib/grafana/dashboards:ro", GRAFANA)
        scope.callback(replay.docker, "rm", "-f", "-v", grafana)
        if not LINUX:
            grafana_port = replay.port(grafana, 3000)
        site = f"http://127.0.0.1:{grafana_port}"
        login = "Basic " + base64.b64encode(f"admin:{look}".encode()).decode()

        def grafana_api(path, body=None):
            request = urllib.request.Request(site + path, headers={"authorization": login, "content-type": "application/json"},
                                             data=None if body is None else json.dumps(body).encode())
            with urllib.request.urlopen(request, timeout=30) as answer:
                return json.loads(answer.read())

        until(lambda: (replay.http_ok(site + "/api/health"), None), "Grafana starting", 120)
        # Provisioning finishes a moment after the server answers.
        until(lambda: (lambda found: ([f["uid"] for f in found] == [dashboard["uid"]], found))(
            grafana_api("/api/search?query=" + urllib.parse.quote(dashboard["title"]))), "the dashboard being provisioned", 60)
        assert grafana_api("/api/datasources/uid/prom")["type"] == "prometheus"
        assert grafana_api("/api/datasources/uid/prom/health")["status"] == "OK"
        for title, target in queries:
            answer = grafana_api("/api/ds/query", {"from": "now-5m", "to": "now", "queries": [dict(
                target, datasource={"type": "prometheus", "uid": "prom"}, instant=True, range=False)]})["results"][target["refId"]]
            assert "error" not in answer, (title, answer)
            values = [v for frame in answer["frames"] for column in frame["data"]["values"] for v in column]
            assert values, ("no data", title, target["expr"])
        print(f"  Grafana {grafana_api('/api/health')['version']}: {len(queries)} panels answer")
        if os.environ.get("HOLD"):
            print(f"  hold: {site}/d/{dashboard['uid']} (anonymous viewer); remove {os.environ['HOLD']} to go on", flush=True)
            Path(os.environ["HOLD"]).write_text("")
            while Path(os.environ["HOLD"]).exists():
                time.sleep(2)

        # The faults pass and the failed and stale events leave the log.
        DOWN.clear()
        for holder in locks:
            holder.stdin.close()
            holder.wait(timeout=30)
        pruned = replay.post(f"http://127.0.0.1:{servers['main']['management']}/events/prune",
                             {"older_than_seconds": 0, "status": ["error", "pending"]}, {"x-hasura-admin-secret": secret})
        assert pruned["body"] == {"removed": 2}, pruned
        cleared = {("PgGqlEventsLagging", "main"), ("PgGqlEventsFailed", "main"), ("PgGqlEventBacklogUnreadable", "stuck")}
        until(lambda: (not cleared & firing(), cleared & firing()), "alerts still firing", 120)
    print(f"alerts passed: all {len(rules)} rules fired in Prometheus, Grafana loaded the dashboard and its {len(queries)} "
          "panels have data, pruning cleared the event alerts")


if __name__ == "__main__":
    main()
