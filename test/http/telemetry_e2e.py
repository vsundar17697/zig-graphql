"""Telemetry (G3.11): one request followed from authentication to PostgreSQL,
bounded metrics, the audit record, and a collector that is slow or gone.

    zig build && python3 test/http/telemetry_e2e.py
"""
import contextlib
import http.server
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
sys.path.insert(0, str(ROOT / "test/replay"))
import replay  # noqa: E402

ROW = "row-value-never-in-signals"
SEED = f"""
CREATE TABLE item (id int PRIMARY KEY, name text);
INSERT INTO item VALUES (1, '{ROW}');
"""
METADATA = {"version": 1, "tables": ["item"], "roles": [
    {"name": "user", "select": [{"collection": "item", "columns": ["id", "name"], "predicate": {},
                                 "insert_columns": ["id", "name"]}]}]}
PARENT = "00f067aa0ba902b7"


class Collector(http.server.BaseHTTPRequestHandler):
    batches, delay, received = [], 0.0, {}

    def do_POST(self):
        body = self.rfile.read(int(self.headers["content-length"]))
        time.sleep(type(self).delay)
        type(self).received.setdefault(self.path, []).append((dict(self.headers), json.loads(body)))
        if self.path == "/v1/traces":
            type(self).batches.append(body.decode())
        self.send_response(200)
        self.send_header("content-length", "2")
        self.end_headers()
        self.wfile.write(b"{}")

    def log_message(self, *args):
        pass


def send(url, headers=None, body=None):
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(url, data, {"Content-Type": "application/json", **(headers or {})})
    try:
        with urllib.request.urlopen(request, timeout=15) as response:
            return response.status, response.read().decode(), response.headers
    except urllib.error.HTTPError as error:
        with error:
            return error.code, error.read().decode(), error.headers


def spans(trace_id):
    found = []
    for batch in Collector.batches:
        for resource in json.loads(batch)["resourceSpans"]:
            for scope in resource["scopeSpans"]:
                found += [span for span in scope["spans"] if span["traceId"] == trace_id]
    return found


def attributes(span):
    return {item["key"]: next(iter(item["value"].values())) for item in span["attributes"]}


def metric(text, name):
    for line in text.splitlines():
        if line.startswith(name + " "):
            return float(line.rsplit(" ", 1)[1])
    raise AssertionError(f"no metric {name}")


def signalled(base, scope, secret, log):
    """Metrics and log lines sent to a collector as OTLP, beside `/metrics` and standard error."""
    Collector.received.clear()
    collector = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Collector)
    collector.daemon_threads = True
    threading.Thread(target=collector.serve_forever, daemon=True).start()
    scope.callback(collector.server_close)
    scope.callback(collector.shutdown)
    at = f"http://127.0.0.1:{collector.server_port}"
    key = secrets.token_hex(16)
    environment = dict(base, PG_GQL_OTLP_ENDPOINT=at + "/v1/traces", PG_GQL_OTLP_METRICS_ENDPOINT=at + "/v1/metrics",
                       PG_GQL_OTLP_LOGS_ENDPOINT=at + "/v1/logs", PG_GQL_OTLP_METRICS_SECONDS="1",
                       PG_GQL_OTLP_HEADERS=json.dumps([{"name": "x-collector-key", "value": key}]),
                       PG_GQL_TELEMETRY_QUEUE="1024")
    for name in ("PG_GQL_OTLP_METRICS_ENDPOINT", "PG_GQL_OTLP_LOGS_ENDPOINT"):
        refused = subprocess.run([str(ROOT / "zig-out/bin/pg-gql-server")], capture_output=True, text=True, timeout=60,
                                 env=dict(environment, PG_GQL_LISTEN_PORT=replay.free_port(),
                                          **{name: "http://collector.example.test/v1"}))
        assert refused.returncode != 0 and "InsecureOtlpEndpoint" in refused.stderr, refused.stderr[:600]

    port = replay.free_port()
    with log.open("w") as sink:
        process = subprocess.Popen([str(ROOT / "zig-out/bin/pg-gql-server")],
                                   env=dict(environment, PG_GQL_LISTEN_PORT=port), stdout=subprocess.DEVNULL, stderr=sink)
    scope.callback(process.wait, timeout=10)
    scope.callback(process.terminate)
    url = f"http://127.0.0.1:{port}"
    replay.wait(lambda: replay.http_ok(url + "/readyz"), "server")
    trace = secrets.token_hex(16)
    assert send(url + "/v1/graphql", {"x-hasura-admin-secret": secret, "traceparent": f"00-{trace}-{PARENT}-01"},
                {"query": "mutation { delete_item(where: {id: {_eq: 99}}) { affected_rows } }"})[0] == 200

    def records():
        return [record for _, body in Collector.received.get("/v1/logs", []) for resource in body["resourceLogs"]
                for part in resource["scopeLogs"] for record in part["logRecords"]]

    def measured():
        found = Collector.received.get("/v1/metrics", [])
        if not found:
            return {}
        body = found[-1][1]
        return {m["name"]: m for m in body["resourceMetrics"][0]["scopeMetrics"][0]["metrics"]}

    def count(name, route):
        points = measured().get(name, {}).get("histogram", {}).get("dataPoints", [])
        for point in points:
            if attributes(point).get("route") == route:
                return point
        return {"count": "0"}

    # The audit record reaches the collector as it reaches standard error.
    replay.wait(lambda: any(trace in record["body"]["stringValue"] for record in records()), "exported log")
    audit = next(r for r in records() if trace in r["body"]["stringValue"])
    assert audit["severityText"] == "INFO" and audit["severityNumber"] == 9 and int(audit["timeUnixNano"]) > 10**18, audit
    assert audit["body"]["stringValue"] in log.read_text(), audit

    replay.wait(lambda: int(count("pg_gql_request_duration_seconds", "graphql")["count"]) == 1, "exported metrics")
    point = count("pg_gql_request_duration_seconds", "graphql")
    assert sum(int(n) for n in point["bucketCounts"]) == 1, point
    assert len(point["bucketCounts"]) == len(point["explicitBounds"]) + 1 and point["explicitBounds"][0] == 0.001, point
    sent = measured()
    total = sent["pg_gql_http_requests_total"]["sum"]
    assert total["isMonotonic"] is True and total["aggregationTemporality"] == 2, total
    assert sent["pg_gql_db_pool_capacity"]["gauge"]["dataPoints"][0]["asDouble"] > 0, sent["pg_gql_db_pool_capacity"]
    for headers, _ in [entry for entries in Collector.received.values() for entry in entries]:
        assert {k.lower(): v for k, v in headers.items()}.get("x-collector-key") == key, headers
    assert key not in log.read_text()


def main():
    password, secret = secrets.token_hex(32), secrets.token_hex(32)
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        db = replay.docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                           "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES, "-c", "log_statement=all")
        scope.callback(replay.docker, "rm", "-f", "-v", db)
        replay.wait(lambda: subprocess.run(
            ["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0,
            "database startup")
        subprocess.run(["docker", "exec", "-i", db, "psql", "-q", "-v", "ON_ERROR_STOP=1", "-U", "pggql"],
                       input=SEED, text=True, check=True, stdout=subprocess.DEVNULL)
        replay.bind("pggql", "127.0.0.1", replay.port(db, 5432), "pggql", password)

        collector = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Collector)
        collector.daemon_threads = True
        threading.Thread(target=collector.serve_forever, daemon=True).start()

        path = Path(directory) / "metadata.json"
        path.write_text(json.dumps(METADATA))
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        base = dict(clean, PG_GQL_DB_PORT=replay.port(db, 5432), PG_GQL_DB_PASSWORD=password,
                    PG_GQL_DB_NAME="pggql", PG_GQL_LISTEN_HOST="127.0.0.1", PG_GQL_ADMIN_SECRET=secret,
                    PG_GQL_METADATA_FILE=str(path), PG_GQL_TELEMETRY_QUEUE="4",
                    PG_GQL_OTLP_ENDPOINT=f"http://127.0.0.1:{collector.server_port}/v1/traces")

        refused = subprocess.run([str(ROOT / "zig-out/bin/pg-gql-server")], capture_output=True, text=True, timeout=60,
                                 env=dict(base, PG_GQL_LISTEN_PORT=replay.free_port(),
                                          PG_GQL_OTLP_ENDPOINT="http://collector.example.test/v1/traces"))
        assert refused.returncode != 0 and "InsecureOtlpEndpoint" in refused.stderr, (refused.returncode, refused.stderr[:600])

        port, management, log = replay.free_port(), replay.free_port(), Path(directory) / "server.log"
        metrics = f"http://127.0.0.1:{management}/metrics"
        with log.open("w") as sink:
            process = subprocess.Popen([str(ROOT / "zig-out/bin/pg-gql-server")],
                                       env=dict(base, PG_GQL_LISTEN_PORT=port, PG_GQL_MANAGEMENT_PORT=management), stdout=subprocess.DEVNULL, stderr=sink)
        scope.callback(process.wait, timeout=10)
        scope.callback(process.terminate)
        url = f"http://127.0.0.1:{port}"
        replay.wait(lambda: replay.http_ok(url + "/readyz"), "server")

        admin = {"x-hasura-admin-secret": secret}
        user = dict(admin, **{"x-hasura-role": "user", "x-hasura-user-id": "user-7"})

        def ask(query, headers=user, trace=None):
            sent = dict(headers, traceparent=f"00-{trace}-{PARENT}-01") if trace else headers
            return send(url + "/v1/graphql", sent, {"query": query})

        def audited(trace):
            found = [line.split("audit ", 1)[1] for line in log.read_text().splitlines()
                     if "audit " in line and trace in line]
            return [json.loads(line) for line in found]

        # One request, followed from authentication to the database.
        read, write, denied, clash = (secrets.token_hex(16) for _ in range(4))
        status, _, headers = ask("{ item { id name } }", trace=read)
        assert status == 200 and headers["x-request-id"] == read, (status, headers)
        replay.wait(lambda: spans(read), "exported spans")
        found = spans(read)
        root = next(span for span in found if span["name"] == "request")
        assert root["parentSpanId"] == PARENT and root["status"]["code"] == 1, root
        names = [span["name"] for span in found if span is not root]
        assert names[:3] == ["authenticate", "plan", "pool_wait"] and names[-1] == "respond" and "sql" in names, names
        for span in found:
            assert int(root["startTimeUnixNano"]) <= int(span["startTimeUnixNano"]) <= int(span["endTimeUnixNano"])
            assert int(span["endTimeUnixNano"]) <= int(root["endTimeUnixNano"]), (span["name"], found)
            assert span is root or span["parentSpanId"] == root["spanId"]
        statements = subprocess.run(["docker", "logs", db], capture_output=True, text=True).stderr
        assert f"/*trace_id='{read}'*/" in statements, statements[-800:]
        assert not audited(read), "a plain read is not audited"

        # Writes, refusals and errors inside a 200 are.
        status, body, _ = ask('mutation { insert_item(objects: [{id: 2, name: "b"}]) { affected_rows } }', trace=write)
        assert status == 200 and "errors" not in body, body
        replay.wait(lambda: audited(write), "audit record")
        entry, = audited(write)
        assert (entry["role"], entry["user"], entry["write"], entry["errors"]) == ("user", "user-7", True, 0), entry
        status, _, _ = send(url + "/v1/graphql", {"x-hasura-admin-secret": "wrong", "traceparent":
                            f"00-{denied}-{PARENT}-01"}, {"query": "{ item { id } }"})
        assert status == 401
        replay.wait(lambda: audited(denied), "audit record")
        entry, = audited(denied)
        assert entry["status"] == 401 and entry["role"] is None and entry["user"] is None, entry
        status, body, _ = ask('mutation { insert_item(objects: [{id: 1, name: "c"}]) { affected_rows } }', trace=clash)
        assert status == 200 and "errors" in body, body
        replay.wait(lambda: audited(clash), "audit record")
        entry, = audited(clash)
        assert entry["errors"] == 1 and entry["write"] and entry["sqlstate"] == "23505", entry
        replay.wait(lambda: spans(clash), "failed request spans")
        root = next(span for span in spans(clash) if span["name"] == "request")
        assert root["status"]["code"] == 2 and attributes(root)["db.response.status_code"] == "23505", root

        # A request with more stages than are kept says so.
        long = secrets.token_hex(16)
        status, body, _ = send(url + "/v1/graphql", dict(user, traceparent=f"00-{long}-{PARENT}-01"),
                               [{"query": "{ item { id } }"}] * 10)
        assert status == 200, body
        replay.wait(lambda: spans(long), "long request spans")
        root = next(span for span in spans(long) if span["name"] == "request")
        assert int(attributes(root)["pg_gql.spans_dropped"]) > 0, root

        # Metrics exist only on the management listener, and keep a fixed set of series.
        assert send(url + "/metrics", admin)[0] == 404
        before = send(metrics)[1]
        for index in range(20):
            ask(f"query Caller{index} {{ unknown_{index} }}", dict(admin, **{"x-hasura-role": f"role{index}"}))
            send(url + f"/nothing/{index}", admin)
        after = send(metrics)[1]
        series = lambda text: sorted(line.rsplit(" ", 1)[0] for line in text.splitlines() if not line.startswith("#"))
        assert series(before) == series(after), set(series(after)) ^ set(series(before))
        assert metric(after, 'pg_gql_db_errors_total{sqlstate_class="23"}') == 1
        assert metric(after, 'pg_gql_response_errors_total{route="graphql"}') >= 1
        assert metric(after, 'pg_gql_request_duration_seconds_count{route="graphql"}') >= 4
        assert metric(after, "pg_gql_db_statement_duration_seconds_count") >= 4
        assert metric(after, "pg_gql_db_pool_wait_seconds_count") >= 4

        # A slow collector costs events, counted, and no request waits for it.
        Collector.delay = 1.5
        started = time.monotonic()
        for _ in range(60):
            assert ask("{ item { id } }")[0] == 200
        assert time.monotonic() - started < 8, "requests waited for the collector"
        assert metric(send(metrics)[1], "pg_gql_telemetry_events_dropped_total") > 0
        collector.shutdown()
        collector.server_close()
        for _ in range(3):
            assert ask("{ item { id } }")[0] == 200
        replay.wait(lambda: metric(send(metrics)[1],
                                   "pg_gql_telemetry_export_failures_total") > 0, "export failures")

        signalled(base, scope, secret, Path(directory) / "signals.log")

        # No signal carries a secret, a row value or a query.
        signals = "".join(Collector.batches) + log.read_text() + send(metrics)[1]
        for hidden in (secret, password, ROW, "insert_item", "Caller3", "role3"):
            assert hidden not in signals, hidden
    print("telemetry passed")


if __name__ == "__main__":
    main()
