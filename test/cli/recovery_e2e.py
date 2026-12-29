"""Migration recovery (G6.10): a rollout that stops at one tenant resumes while
the others are served; a promoted standby has each tenant's ledger and rows, and
no other's; a server left at an earlier epoch writes nothing; and the step is
rolled back there. Run `zig build` first.

    python3 test/cli/recovery_e2e.py
"""
import base64
import contextlib
import hashlib
import hmac
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test", "test/replay"):
    sys.path.insert(0, str(ROOT / directory))
from relay import Relay  # noqa: E402
import replay  # noqa: E402

BIN = ROOT / "zig-out/bin"
TENANTS = {"north": 1000000, "south": 2000000}


def main():
    clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        password, key = secrets.token_hex(24), secrets.token_hex(32)
        network = replay.docker("network", "create", f"pggql-recovery-{os.getpid()}")
        scope.callback(replay.docker, "network", "rm", network)
        primary = replay.docker("run", "-d", "--network", network, "--network-alias", "primary", "-p", "127.0.0.1::5432",
                                "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(replay.docker, "rm", "-f", "-v", primary)

        def psql(sql, container=primary, database="shop"):
            done = subprocess.run(["docker", "exec", "-i", container, "psql", "-qAt", "-v", "ON_ERROR_STOP=1", "-U", "pggql",
                                   "-d", database], input=sql, capture_output=True, text=True, timeout=60)
            assert done.returncode == 0, (sql, done.stderr)
            return done.stdout.strip()

        def ready(container):
            return subprocess.run(["docker", "exec", container, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]
                                  ).returncode == 0

        replay.wait(lambda: ready(primary), "primary startup")
        primary_port = int(replay.port(primary, 5432))
        replay.docker("exec", primary, "bash", "-c", 'echo "host replication all all scram-sha-256" >> "$PGDATA/pg_hba.conf"')
        psql("SELECT pg_reload_conf()", database="pggql")
        psql("CREATE DATABASE shop", database="pggql")
        standby = replay.docker("run", "-d", "--network", network, "-p", "127.0.0.1::5432", "--user", "postgres",
                                "-e", "PGPASSWORD=" + password, "--entrypoint", "bash", replay.POSTGRES, "-c",
                                "pg_basebackup -h primary -U pggql -D /tmp/data -R -X stream -c fast && "
                                "chmod 700 /tmp/data && exec postgres -D /tmp/data")
        scope.callback(replay.docker, "rm", "-f", "-v", standby)
        replay.wait(lambda: ready(standby), "standby startup")
        standby_port = int(replay.port(standby, 5432))
        psql("ALTER SYSTEM SET synchronous_standby_names = '*'", database="pggql")
        psql("SELECT pg_reload_conf()", database="pggql")
        replay.wait(lambda: psql("SELECT sync_state FROM pg_stat_replication", database="pggql") == "sync", "synchronous standby")

        def write(name, value):
            path = directory / name
            path.parent.mkdir(exist_ok=True)
            path.write_text(value if isinstance(value, str) else json.dumps(value))
            return path

        def targets(name, port):
            return write(name, {"db": {"host": "127.0.0.1", "port": port, "user": "pggql", "database": "shop"}})

        def manifest(name, serves=None, **epochs):
            value = {"project": "shop", "isolation": "schema",
                     "tenants": [{"id": t, "target": "db", "schema": t, "epoch": epochs.get(t, 1)} for t in TENANTS],
                     "members": [{"issuer": "i", "subject": t, "tenant": t, "roles": ["user"]} for t in TENANTS]}
            if serves:
                value["serves"] = serves
            return write(name, value)

        def cli(*args, error=None, behind=False):
            done = subprocess.run([str(BIN / "pg-gql"), *map(str, args)], capture_output=True, text=True, timeout=90,
                                  env=dict(clean, PGPASSWORD=password))
            report = json.loads(done.stdout)
            if error:
                assert report.get("error") == error and done.returncode != 0, (args, report)
            else:
                # A target left behind is reported with a status of its own.
                assert (done.returncode != 0) == behind, (args, report, done.stderr[-1500:])
            return report

        def applied(report):
            return [[step.split("_")[0] for step in target["applied"]] for target in report["targets"]]

        write("r2/0001_orders.sql", "CREATE TABLE orders (id integer PRIMARY KEY, sku text NOT NULL);\n")
        write("r1/0001_orders.sql", "CREATE TABLE orders (id integer PRIMARY KEY, sku text NOT NULL);\n")
        write("r2/0002_short.sql", "ALTER TABLE orders ADD CONSTRAINT short CHECK (length(sku) < 10);\n")
        write("r2/0002_short.down.sql", "ALTER TABLE orders DROP CONSTRAINT short;\n")
        first, second = directory / "r1", directory / "r2"
        tenancy, before = manifest("tenancy.json"), targets("primary.json", primary_port)
        cli("setup", tenancy, before)
        cli("migrate", tenancy, before, first)
        psql("INSERT INTO south.orders VALUES (1, 'far-too-long-a-sku')")

        relay = Relay(primary_port)
        scope.callback(relay.listener.close)
        metadata = write("metadata.json", {"version": 1, "tables": ["orders"], "roles": [{"name": "user", "select": [{
            "collection": "orders", "columns": ["id", "sku"], "insert_columns": ["id", "sku"], "predicate": {}}]}]})
        base = dict(clean, PG_GQL_DB_HOST="127.0.0.1", PG_GQL_DB_PORT=str(relay.port), PG_GQL_DB_USER="pggql",
                    PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="shop", PG_GQL_METADATA_FILE=str(metadata),
                    PG_GQL_ADMIN_SECRET=secrets.token_hex(32), PG_GQL_JWT_HS256_KEY=key, PG_GQL_JWT_ISSUER="i",
                    PG_GQL_JWT_AUDIENCE="a", PG_GQL_LISTEN_HOST="127.0.0.1", PG_GQL_REQUEST_TIMEOUT_MS="2000",
                    PG_GQL_POOL_WAIT_MS="1000")

        def serve(tenant, served):
            listen = replay.free_port()
            log = open(directory / f"server-{listen}.log", "w+")
            scope.callback(log.close)
            process = subprocess.Popen([str(BIN / "pg-gql-server")], stdout=subprocess.DEVNULL, stderr=log,
                                       env=dict(base, PG_GQL_LISTEN_PORT=listen, PG_GQL_TENANCY_PATH=str(served)))
            scope.callback(process.wait, timeout=30)
            scope.callback(process.kill)
            replay.wait(lambda: process.poll() is None and replay.http_ok(f"http://127.0.0.1:{listen}/readyz"), tenant)
            return listen

        def token(tenant):
            def part(value):
                return base64.urlsafe_b64encode(json.dumps(value).encode()).rstrip(b"=").decode()

            signed = part({"alg": "HS256", "typ": "JWT"}) + "." + part({
                "iss": "i", "aud": "a", "sub": tenant, "exp": int(time.time()) + 600,
                "https://hasura.io/jwt/claims": {"x-hasura-default-role": "user", "x-hasura-allowed-roles": ["user"]}})
            mac = hmac.new(key.encode(), signed.encode(), hashlib.sha256).digest()
            return {"authorization": "Bearer " + signed + "." + base64.urlsafe_b64encode(mac).rstrip(b"=").decode()}

        def ask(listen, tenant, query):
            try:
                return replay.post(f"http://127.0.0.1:{listen}/v1/graphql", {"query": query}, token(tenant))
            except (OSError, ValueError):
                return {"status": None, "body": {}}

        def insert(listen, tenant, id, sku="x"):
            return ask(listen, tenant, f'mutation {{ insert_orders_one(object: {{id: {id}, sku: "{sku}"}}) {{ id }} }}')

        servers = {tenant: serve(tenant, manifest(f"{tenant}.json", serves=tenant)) for tenant in TENANTS}
        acked, stop, stuck = {tenant: set() for tenant in TENANTS}, threading.Event(), []

        def client(tenant):
            id = TENANTS[tenant]
            while not stop.is_set():
                id += 1
                deadline = time.monotonic() + 90
                while True:
                    body = insert(servers[tenant], tenant, id)["body"]
                    # A repeat of one whose answer was lost finds its key taken.
                    if body.get("data", {}) and not body.get("errors") or "23505" in json.dumps(body) \
                            or "constraint" in json.dumps(body.get("errors", "")):
                        acked[tenant].add(id)
                        break
                    if time.monotonic() > deadline:
                        stuck.append((tenant, id, body))
                        return
                    time.sleep(0.1)

        clients = [threading.Thread(target=client, args=(tenant,), daemon=True) for tenant in TENANTS]
        scope.callback(stop.set)
        for thread in clients:
            thread.start()

        def progress(what):
            wanted = {tenant: len(ids) + 20 for tenant, ids in acked.items()}
            replay.wait(lambda: all(len(acked[t]) >= wanted[t] for t in TENANTS), what)

        progress("load")

        # The step fits north and not south's rows: it stops there, and resumes.
        cli("migrate", tenancy, before, second, error="ServerError")
        assert applied(cli("migrations", tenancy, before, second, behind=True)) == [["0001", "0002"], ["0001"]]
        progress("load after a partial rollout")
        psql("DELETE FROM south.orders WHERE id = 1")
        assert applied(cli("migrate", tenancy, before, second)) == [[], ["0002"]]
        progress("load after the resumed rollout")

        # The primary drops away; the standby takes its place under load.
        replay.docker("pause", primary)
        time.sleep(3)
        psql("SELECT pg_promote()", standby, "pggql")
        relay.switch(standby_port)
        progress("load on the new primary")
        stop.set()
        for thread in clients:
            thread.join(timeout=120)
        assert not stuck and not any(thread.is_alive() for thread in clients), stuck

        after = targets("standby.json", standby_port)
        assert applied(cli("migrations", tenancy, after, second)) == [["0001", "0002"]] * 2
        for tenant, ids in acked.items():
            held = {int(v) for v in psql(f"SELECT id FROM {tenant}.orders", standby).split()}
            assert held == ids, (tenant, len(held - ids), len(ids - held))
        for tenant, other in (("north", "south"), ("south", "north")):
            seen = ask(servers[tenant], tenant, "{ orders { id } }")["body"]["data"]["orders"]
            assert {row["id"] for row in seen} == acked[tenant]
            assert ask(servers[tenant], other, "{ orders { id } }")["status"] == 403

        # North is placed anew while one of its writes is under way: setup waits
        # for it, and after that the server at the old epoch writes nothing.
        def waiting(kind):
            return psql(f"SELECT count(*) FROM pg_stat_activity WHERE wait_event = '{kind}'", standby) != "0"

        holder = subprocess.Popen(["docker", "exec", "-i", standby, "psql", "-qAt", "-U", "pggql", "-d", "shop"],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        scope.callback(holder.kill)
        holder.stdin.write("BEGIN; LOCK TABLE north.orders IN SHARE MODE; SELECT 'held';\n")
        holder.stdin.flush()
        assert holder.stdout.readline().strip() == "held"
        answer = []
        under_way = threading.Thread(target=lambda: answer.append(insert(servers["north"], "north", 5000000)))
        under_way.start()
        replay.wait(lambda: waiting("relation"), "a write under way")
        move = subprocess.Popen([str(BIN / "pg-gql"), "setup", str(manifest("moved.json", north=2)), str(after)],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=dict(clean, PGPASSWORD=password))
        scope.callback(move.kill)
        replay.wait(lambda: waiting("advisory"), "setup waiting for the write")
        holder.communicate("COMMIT;\n", timeout=30)
        under_way.join(timeout=30)
        moved_report = move.communicate(timeout=30)
        assert move.returncode == 0, moved_report
        assert answer[0]["body"]["data"], answer
        refused = insert(servers["north"], "north", 5000001)["body"]
        assert refused["errors"][0]["extensions"]["code"] == "tenant-unavailable", refused
        assert psql("SELECT count(*) FROM north.orders WHERE id = 5000001", standby) == "0"
        assert insert(servers["south"], "south", 5000002)["body"]["data"], "south is where it was"
        current = serve("north", manifest("north-2.json", serves="north", north=2))
        assert insert(current, "north", 5000003)["body"]["data"]

        # And the step is taken back on the new primary.
        assert insert(current, "north", 5000004, "far-too-long-a-sku")["body"].get("errors")
        moved = manifest("moved.json", north=2)
        cli("rollback", moved, after, second, "0001_orders.sql")
        assert applied(cli("migrations", moved, after, second, behind=True)) == [["0001"]] * 2
        assert insert(current, "north", 5000004, "far-too-long-a-sku")["body"]["data"]
    print(f"recovery passed: partial rollout under load, promotion with {sum(map(len, acked.values()))} writes, "
          "ledger, isolation, stale epoch and rollback")


if __name__ == "__main__":
    main()
