"""Performance baseline: raw SQL, Hasura v2 and pg-gql on one seeded database (G0.08).

    zig build -Doptimize=ReleaseSafe && python3 test/perf/baseline.py OUT.json

Starts its own PostgreSQL and Hasura containers and removes them. Latency is
measured from each request's scheduled time, so a stall is not hidden. Run it
on an otherwise idle machine; the report records the load it saw.
"""
import contextlib
import glob
import http.client
import json
import os
from pathlib import Path
import platform
import random
import secrets
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import uuid

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / "test/replay"))
from replay import FLAGS, HASURA, POSTGRES, docker, free_port, http_ok, port, post, wait  # noqa: E402
sys.path.insert(0, str(ROOT / "test"))
from bind import bind  # noqa: E402

PGBENCH = "/opt/homebrew/opt/libpq/bin/pgbench" if os.path.exists("/opt/homebrew/opt/libpq/bin/pgbench") else "pgbench"
TENANTS = 100
CONNECTIONS = 16

# 100k parents and 1M children. Tenant 1 holds 30%; 100 parents hold half the lines.
SEED = """
CREATE TABLE orders (id integer PRIMARY KEY, tenant_id integer NOT NULL, status text NOT NULL, total integer NOT NULL);
CREATE TABLE order_line (id integer PRIMARY KEY, order_id integer NOT NULL REFERENCES orders, sku text NOT NULL, qty integer NOT NULL);
INSERT INTO orders SELECT i, CASE WHEN i % 10 < 3 THEN 1 ELSE 2 + i % 99 END,
  (ARRAY['new','paid','sent'])[1 + i % 3], i % 1000 FROM generate_series(1, 100000) i;
INSERT INTO order_line SELECT i, CASE WHEN i <= 500000 THEN 1000 * (1 + (i - 1) / 5000) ELSE 1 + i % 100000 END,
  'sku-' || i % 5000, 1 + i % 9 FROM generate_series(1, 1000000) i;
CREATE INDEX ON orders (tenant_id, id);
CREATE INDEX ON order_line (order_id, id);
CREATE EXTENSION pg_stat_statements;
ANALYZE;
"""

LINES = "(SELECT coalesce(json_agg(l), '[]') FROM (SELECT {columns} FROM order_line WHERE order_id = o.id ORDER BY id {limit}) l) AS order_line_by_order_id"

# name: (requests per second, GraphQL document, variables, pgbench script)
WORKLOADS = {
    "point": (200,
        "query($id: Int!) { orders_by_pk(id: $id) { id total } }",
        lambda r: {"id": r.randrange(1, 100001)},
        "\\set id random(1, 100000)\nSELECT row_to_json(t) FROM (SELECT id, total FROM orders WHERE id = :id) t;"),
    "hot_tenant": (100,
        "{ orders(where: {tenant_id: {_eq: 1}}, order_by: {id: asc}, limit: 50) { id total } }",
        lambda r: None,
        "SELECT json_agg(t) FROM (SELECT id, total FROM orders WHERE tenant_id = 1 ORDER BY id LIMIT 50) t;"),
    "uneven_join": (100,
        "query($t: Int!) { orders(where: {tenant_id: {_eq: $t}}, order_by: {id: asc}, limit: 20) "
        "{ id order_line_by_order_id(order_by: {id: asc}, limit: 10) { sku qty } } }",
        lambda r: {"t": r.randrange(1, TENANTS + 1)},
        "\\set t random(1, 100)\nSELECT json_agg(t) FROM (SELECT o.id, " + LINES.format(columns="sku, qty", limit="LIMIT 10")
        + " FROM orders o WHERE tenant_id = :t ORDER BY o.id LIMIT 20) t;"),
    "large_json": (5,
        "{ orders(where: {tenant_id: {_eq: 1}}, order_by: {id: asc}, limit: 1000) "
        "{ id status total order_line_by_order_id(order_by: {id: asc}) { id sku qty } } }",
        lambda r: None,
        "SELECT json_agg(t) FROM (SELECT o.id, o.status, o.total, " + LINES.format(columns="id, sku, qty", limit="")
        + " FROM orders o WHERE tenant_id = 1 ORDER BY o.id LIMIT 1000) t;"),
}


def percentiles(milliseconds):
    ordered = sorted(milliseconds)
    at = lambda q: round(ordered[min(len(ordered) - 1, int(q * len(ordered)))], 2)
    return {"n": len(ordered), "p50": at(0.50), "p95": at(0.95), "p99": at(0.99)}


class Client:
    """One keep-alive connection, reopened when the server closes it."""

    def __init__(self, port_number, headers):
        self.port, self.headers, self.connection = int(port_number), headers, None

    def request(self, body, method="POST", path="/v1/graphql"):
        for attempt in (0, 1):
            if self.connection is None:
                self.connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)
            try:
                self.connection.request(method, path, body, self.headers)
                response = self.connection.getresponse()
                raw = response.read()
                if response.will_close:
                    self.close()
                if response.status != 200 or raw.startswith(b'{"errors"'):
                    raise RuntimeError(f"{response.status} {raw[:200]!r}")
                return raw
            except (http.client.HTTPException, ConnectionError):
                self.close()
                if attempt:
                    raise

    def close(self):
        if self.connection:
            self.connection.close()
        self.connection = None


def body_of(name, rng):
    _, query, variables, _ = WORKLOADS[name]
    values = variables(rng)
    return json.dumps({"query": query, **({"variables": values} if values else {})}).encode()


def paced(port_number, headers, name, rate, seconds):
    """Open loop: request i is due at i/rate, whatever earlier ones did."""
    total, start = int(rate * seconds), time.perf_counter() + 0.2
    taken, lock, latencies, failures = [0], threading.Lock(), [], []

    def run(seed):
        client, rng = Client(port_number, headers), random.Random(seed)
        while True:
            with lock:
                index = taken[0]
                if index >= total:
                    break
                taken[0] += 1
            due = start + index / rate
            time.sleep(max(0, due - time.perf_counter()))
            try:
                client.request(body_of(name, rng))
                latencies.append((time.perf_counter() - due) * 1000)
            except (RuntimeError, OSError, http.client.HTTPException) as error:
                failures.append(str(error))
        client.close()

    threads = [threading.Thread(target=run, args=(seed,)) for seed in range(CONNECTIONS)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    elapsed = time.perf_counter() - start
    return {**percentiles(latencies), "failures": len(failures), "first_failure": (failures or [None])[0],
            "achieved_rps": round(len(latencies) / elapsed, 1)}


def sequential(port_number, headers, name, count):
    client, rng, latencies = Client(port_number, headers), random.Random(1), []
    size = 0
    for _ in range(count):
        body = body_of(name, rng)
        began = time.perf_counter()
        size = len(client.request(body))
        latencies.append((time.perf_counter() - began) * 1000)
    client.close()
    return {**percentiles(latencies), "response_bytes": size}


def pgbench(env, directory, name, connections, rate=None, seconds=None, count=None):
    script = Path(directory) / f"{name}.sql"
    script.write_text(WORKLOADS[name][3] + "\n")
    prefix = str(Path(directory) / uuid.uuid4().hex)
    arguments = [PGBENCH, "-n", "-M", "prepared", "-c", str(connections), "-j", str(min(4, connections)),
                 "-f", str(script), "-l", f"--log-prefix={prefix}"]
    arguments += ["-R", str(rate), "-T", str(seconds)] if rate else ["-t", str(count)]
    subprocess.run(arguments, env=env, check=True, capture_output=True, timeout=600)
    latencies = [int(line.split()[2]) / 1000 for path in glob.glob(prefix + "*")
                 for line in Path(path).read_text().splitlines()]
    return percentiles(latencies)


def container_cpu(container):
    text = docker("exec", container, "sh", "-c",
                  "cat /sys/fs/cgroup/cpu.stat 2>/dev/null || cat /sys/fs/cgroup/cpuacct/cpuacct.usage")
    if "usage_usec" not in text:  # cgroup v1: nanoseconds
        return int(text) / 1e9
    return int(dict(line.split() for line in text.splitlines())["usage_usec"]) / 1e6


def container_rss_mb(container):
    """Resident size of the engine process (the largest in the container)."""
    text = docker("exec", container, "sh", "-c", "grep -h VmRSS /proc/[0-9]*/status")
    return round(max(int(line.split()[1]) for line in text.splitlines()) / 1024, 1)


def process_usage(pid):
    if sys.platform == "linux":  # ps there counts whole seconds
        fields = Path(f"/proc/{pid}/stat").read_text().rpartition(")")[2].split()
        return ((int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK"),
                round(int(fields[21]) * os.sysconf("SC_PAGE_SIZE") / 2**20, 1))
    cpu, rss = subprocess.check_output(["ps", "-o", "time=,rss=", "-p", str(pid)], text=True).split()
    seconds = 0.0
    for part in cpu.split(":"):
        seconds = seconds * 60 + float(part)
    return seconds, round(int(rss) / 1024, 1)


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    seconds = int(os.environ.get("BASELINE_SECONDS", "20"))
    key = secrets.token_hex(32)
    binary = ROOT / "zig-out/bin/pg-gql-server"
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        net = "pg-gql-perf-" + uuid.uuid4().hex
        docker("network", "create", net)
        scope.callback(docker, "network", "rm", net)

        def start(*args):
            cid = docker("run", "-d", "--network", net, *args)
            scope.callback(docker, "rm", "-f", "-v", cid)
            return cid

        db = start("--network-alias", "fixture", "--shm-size=256m", "-p", f"127.0.0.1:{free_port()}:5432",
                   "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + key, POSTGRES,
                   "-c", "shared_preload_libraries=pg_stat_statements", "-c", "shared_buffers=256MB")
        ready = lambda: subprocess.run(
            ["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0
        wait(ready, "database startup")

        def psql(sql):
            return subprocess.run(
                ["docker", "exec", "-i", db, "psql", "-q", "-t", "-A", "-v", "ON_ERROR_STOP=1", "-U", "pggql"],
                input=sql, text=True, check=True, capture_output=True, timeout=600).stdout.strip()

        psql(SEED)
        db_port = port(db, 5432)
        bind("pggql", "127.0.0.1", db_port, "pggql", key)
        sql_env = dict(os.environ, PGHOST="127.0.0.1", PGPORT=db_port, PGUSER="pggql",
                       PGPASSWORD=key, PGDATABASE="pggql")
        headers = {"Content-Type": "application/json", "x-hasura-admin-secret": key}

        env_flags = dict(FLAGS, HASURA_GRAPHQL_ADMIN_SECRET=key, HASURA_GRAPHQL_PG_CONNECTIONS=str(CONNECTIONS),
                         HASURA_GRAPHQL_ENABLED_LOG_TYPES="startup",
                         HASURA_GRAPHQL_DATABASE_URL=f"postgres://pggql:{key}@fixture:5432/pggql")
        hasura_port = free_port()
        hge = start("-p", f"127.0.0.1:{hasura_port}:8080",
                    *[item for k, v in env_flags.items() for item in ("-e", f"{k}={v}")], HASURA)
        wait(lambda: http_ok(f"http://127.0.0.1:{hasura_port}/healthz"), "Hasura startup")
        for body in (
            {"type": "pg_track_table", "args": {"source": "default", "table": "orders"}},
            {"type": "pg_track_table", "args": {"source": "default", "table": "order_line"}},
            {"type": "pg_create_array_relationship", "args": {
                "source": "default", "table": "orders", "name": "order_line_by_order_id",
                "using": {"foreign_key_constraint_on": {"table": "order_line", "column": "order_id"}}}},
        ):
            response = post(f"http://127.0.0.1:{hasura_port}/v1/metadata", body, {"x-hasura-admin-secret": key})
            if response["status"] != 200:
                raise RuntimeError(response)

        zig_port = free_port()
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        zig_env = dict(clean, PG_GQL_DB_PORT=db_port, PG_GQL_DB_PASSWORD=key, PG_GQL_DB_NAME="pggql",
                       PG_GQL_ADMIN_SECRET=key, PG_GQL_TRACKED_TABLES="orders,order_line",
                       PG_GQL_POOL_SIZE=str(CONNECTIONS), PG_GQL_MAX_ROWS="50000",
                       PG_GQL_LISTEN_HOST="127.0.0.1",
                       PG_GQL_LISTEN_PORT=zig_port)

        def start_zig():
            process = subprocess.Popen([str(binary)], env=zig_env, stdout=subprocess.DEVNULL,
                                       stderr=subprocess.DEVNULL)
            wait(lambda: process.poll() is None and http_ok(f"http://127.0.0.1:{zig_port}/readyz"), "pg-gql startup")
            return process

        zig = start_zig()
        scope.callback(lambda: (zig.terminate(), zig.wait(timeout=10)))
        ports = {"v2": hasura_port, "zig": zig_port}

        report = {"host": {"machine": platform.machine(), "system": platform.platform(), "cpus": os.cpu_count(),
                           "load_before": os.getloadavg(), "containers": docker("ps", "-q").count("\n") + 1},
                  "images": {"postgres": POSTGRES, "hasura": HASURA},
                  "zig_binary_bytes": binary.stat().st_size, "seconds_per_paced_run": seconds,
                  "connections": CONNECTIONS, "workloads": {}}

        # Both engines must answer every workload with the same data before timing.
        for name in WORKLOADS:
            answers = [json.loads(Client(ports[engine], headers).request(body_of(name, random.Random(7))))
                       for engine in ("v2", "zig")]
            if answers[0] != answers[1]:
                raise RuntimeError(f"{name}: engines disagree")

        for name, (rate, *_) in WORKLOADS.items():
            single = 30 if name == "large_json" else 300
            entry = report["workloads"][name] = {"rate": rate, "sql": {}, "v2": {}, "zig": {}}
            entry["sql"]["single"] = pgbench(sql_env, directory, name, 1, count=single)
            psql("SELECT pg_stat_statements_reset();")
            db_cpu = container_cpu(db)
            entry["sql"]["paced"] = pgbench(sql_env, directory, name, CONNECTIONS, rate=rate, seconds=seconds)
            entry["sql"]["db_cpu_ms_per_request"] = round(
                (container_cpu(db) - db_cpu) * 1000 / entry["sql"]["paced"]["n"], 3)
            for engine in ("v2", "zig"):
                result = entry[engine]
                sequential(ports[engine], headers, name, 20)  # warm up
                result["single"] = sequential(ports[engine], headers, name, single)
                psql("SELECT pg_stat_statements_reset();")
                db_cpu = container_cpu(db)
                cpu = container_cpu(hge) if engine == "v2" else process_usage(zig.pid)[0]
                result["paced"] = paced(ports[engine], headers, name, rate, seconds)
                count = result["paced"]["n"]
                after = container_cpu(hge) if engine == "v2" else process_usage(zig.pid)[0]
                result["engine_cpu_ms_per_request"] = round((after - cpu) * 1000 / count, 3)
                result["db_cpu_ms_per_request"] = round((container_cpu(db) - db_cpu) * 1000 / count, 3)
                result["db_statements_per_request"] = round(int(psql(
                    "SELECT coalesce(sum(calls), 0) FROM pg_stat_statements "
                    "WHERE query NOT LIKE '%pg_stat_statements%';")) / count, 2)
                result["engine_rss_mb"] = container_rss_mb(hge) if engine == "v2" else process_usage(zig.pid)[1]
                print(name, engine, json.dumps(result), flush=True)
            print(name, "sql", json.dumps(entry["sql"]), flush=True)

        # Cold cache: the first request after PostgreSQL and the engine restart.
        report["cold_first_request_ms"] = {}
        for name in WORKLOADS:
            times = report["cold_first_request_ms"][name] = {}
            for engine in ("v2", "zig"):
                docker("restart", db)
                wait(ready, "database restart")
                if engine == "zig":
                    zig.terminate()
                    zig.wait(timeout=10)
                    zig = start_zig()
                else:
                    docker("restart", hge)
                    wait(lambda: http_ok(f"http://127.0.0.1:{hasura_port}/healthz"), "Hasura restart")
                times[engine] = sequential(ports[engine], headers, name, 1)["p50"]
        report["host"]["load_after"] = os.getloadavg()
        Path(sys.argv[1]).write_text(json.dumps(report, indent=1) + "\n")
        print("cold", json.dumps(report["cold_first_request_ms"]))


if __name__ == "__main__":
    main()
