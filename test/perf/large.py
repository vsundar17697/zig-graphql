"""A database far larger than its memory: 2,000 tenants in the same tables, one of
them with a tenth of the rows. A request may read as much of it as SQL written by
hand for the same answer, whoever asks, and no more because the tables are large.
Counted in the 8 kB blocks PostgreSQL touched, which do not depend on the machine.

    zig build && python3 test/perf/large.py [--orders 20000000] [--keep name] [--on name]

At its full size it takes 14 GB of disk and five minutes, half of it loading.
`--keep` leaves the loaded database running under a name, for `--on` to use again.
"""
import argparse
import contextlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
for place in ("test", "test/perf", "test/replay", "test/operations"):
    sys.path.insert(0, str(ROOT / place))
import replay  # noqa: E402
from uses import signed  # noqa: E402

TENANTS, PASSWORD = 2000, "large"
# Whole pages of the answer, and an index walked twice, are nobody's fault.
SPARE, TIMES = 60, 2.0

SEED = """
CREATE TABLE org (id int PRIMARY KEY, orders bigint NOT NULL, accounts bigint NOT NULL);
CREATE TABLE membership (subject text, tenant_id int, PRIMARY KEY (subject, tenant_id));
INSERT INTO org SELECT t, n, greatest(n / 10, 10) FROM (SELECT t, CASE t WHEN 1 THEN {orders} / 10 ELSE {orders} * 9 / 10 / {others} END AS n FROM generate_series(1, {tenants}) t) s;
INSERT INTO membership SELECT 'p' || id, id FROM org;
BEGIN;
CREATE TABLE account (tenant_id int NOT NULL, id bigint NOT NULL, name text NOT NULL, email text NOT NULL, region int NOT NULL);
INSERT INTO account SELECT o.id, n, 'Account ' || n, 'a' || n || '@t' || o.id || '.example', n % 20 FROM org o, generate_series(1, o.accounts) n;
COMMIT;
BEGIN;
CREATE TABLE orders (tenant_id int NOT NULL, id bigint NOT NULL, account_id bigint NOT NULL, status text NOT NULL, placed_at timestamptz NOT NULL, total int NOT NULL);
INSERT INTO orders SELECT o.id, n, 1 + (n * 7919) % o.accounts, CASE WHEN n % 50 = 0 THEN 'open' WHEN n % 7 = 0 THEN 'returned' ELSE 'shipped' END,
  timestamptz '2026-12-01' - (o.orders - n) * interval '3 years' / o.orders, (n * 31) % 5000 FROM org o, generate_series(1, o.orders) n;
COMMIT;
BEGIN;
CREATE TABLE line (tenant_id int NOT NULL, order_id bigint NOT NULL, number int NOT NULL, product int NOT NULL, quantity int NOT NULL);
INSERT INTO line SELECT tenant_id, id, i, (id * 13 + i) % 10000, 1 + i FROM orders, generate_series(1, 3) i;
COMMIT;
SET maintenance_work_mem = '1GB';
ALTER TABLE account ADD PRIMARY KEY (tenant_id, id);
CREATE UNIQUE INDEX ON account (tenant_id, email);
ALTER TABLE orders ADD PRIMARY KEY (tenant_id, id);
CREATE INDEX ON orders (tenant_id, placed_at, id);
CREATE INDEX ON orders (tenant_id, status, placed_at, id);
CREATE INDEX ON orders (tenant_id, account_id, placed_at);
ALTER TABLE line ADD PRIMARY KEY (tenant_id, order_id, number);
CREATE INDEX ON line (tenant_id, product, order_id);
VACUUM ANALYZE;
CREATE EXTENSION pg_stat_statements;
"""


def relation(source, name, target, kind, *columns):
    return {"source": source, "name": name, "target": target, "kind": kind, "columns": [{"source": a, "target": b} for a, b in (("tenant_id", "tenant_id"), *columns)]}


DESCRIBED = {
    "version": 1, "tables": ["account", "orders", "line"], "pages": ["orders"],
    "relationships": [relation("orders", "account", "account", "object", ("account_id", "id")), relation("orders", "lines", "line", "array", ("id", "order_id")),
                      relation("account", "orders", "orders", "array", ("id", "account_id")), relation("line", "order", "orders", "object", ("order_id", "id"))],
    "roles": [
        {"name": "member", "select": [
            {"collection": "account", "columns": ["id", "name", "email", "region"], "predicate": {}, "allow_aggregates": True, "relationships": ["orders"]},
            {"collection": "orders", "columns": ["tenant_id", "id", "account_id", "status", "placed_at", "total"], "predicate": {}, "allow_aggregates": True, "relationships": ["account", "lines"],
             "insert_columns": ["id", "account_id", "status", "placed_at", "total"], "update_columns": ["status"], "allow_delete": True},
            {"collection": "line", "columns": ["order_id", "number", "product", "quantity"], "predicate": {}, "allow_aggregates": True, "relationships": ["order"],
             "insert_columns": ["order_id", "number", "product", "quantity"], "allow_delete": True}]},
        # A rule that looks through a relationship: orders of one region's accounts.
        {"name": "regional", "select": [
            {"collection": "account", "columns": ["id", "name"], "predicate": {"region": {"_eq": 3}}},
            {"collection": "orders", "columns": ["id", "status", "placed_at", "total"], "predicate": {"account": {"region": {"_eq": 3}}}, "relationships": ["account"]}]}]}

# title: (role, GraphQL, SQL for the same answer). {t} is the tenant, {n} an order
# of it, {a} an account of it, {d} a day of the last three years.
READS = {
    "One order, its account and lines": ("member", "{{ orders(where: {{id: {{_eq: {n}}}}}) {{ id total account {{ name }} lines {{ number product }} }} }}",
        "SELECT o.id, a.name, (SELECT json_agg(l) FROM line l WHERE l.tenant_id = {t} AND l.order_id = o.id) FROM orders o JOIN account a ON a.tenant_id = {t} AND a.id = o.account_id WHERE o.tenant_id = {t} AND o.id = {n}"),
    "Newest 20, accounts and lines": ("member", "{{ orders(order_by: [{{placed_at: desc}}, {{id: desc}}], limit: 20) {{ id account {{ name }} lines {{ product quantity }} }} }}",
        "SELECT o.id, (SELECT name FROM account a WHERE a.tenant_id = {t} AND a.id = o.account_id), (SELECT json_agg(l) FROM line l WHERE l.tenant_id = {t} AND l.order_id = o.id) FROM (SELECT * FROM orders WHERE tenant_id = {t} ORDER BY placed_at DESC, id DESC LIMIT 20) o"),
    "Newest 20 of a status": ("member", '{{ orders(where: {{status: {{_eq: "open"}}}}, order_by: [{{placed_at: desc}}, {{id: desc}}], limit: 20) {{ id total }} }}',
        "SELECT id, total FROM orders WHERE tenant_id = {t} AND status = 'open' ORDER BY placed_at DESC, id DESC LIMIT 20"),
    "Before a day": ("member", '{{ orders(where: {{placed_at: {{_lt: "{d}"}}}}, order_by: [{{placed_at: desc}}, {{id: desc}}], limit: 20) {{ id total }} }}',
        "SELECT id, total FROM orders WHERE tenant_id = {t} AND placed_at < '{d}' ORDER BY placed_at DESC, id DESC LIMIT 20"),
    "An account by its address": ("member", '{{ account(where: {{email: {{_eq: "a{a}@t{t}.example"}}}}) {{ id orders(order_by: {{placed_at: desc}}, limit: 5) {{ id total }} orders_aggregate {{ aggregate {{ count sum {{ total }} }} }} }} }}',
        "SELECT a.id, (SELECT json_agg(o) FROM (SELECT id, total FROM orders o WHERE o.tenant_id = {t} AND o.account_id = a.id ORDER BY placed_at DESC LIMIT 5) o), (SELECT json_build_array(count(*), sum(total)) FROM orders o WHERE o.tenant_id = {t} AND o.account_id = a.id) FROM account a WHERE a.tenant_id = {t} AND a.email = 'a{a}@t{t}.example'"),
    "Orders of an account by name": ("member", '{{ orders(where: {{account: {{email: {{_eq: "a{a}@t{t}.example"}}}}}}, order_by: {{id: asc}}, limit: 20) {{ id }} }}',
        "SELECT o.id FROM account a JOIN orders o ON o.tenant_id = {t} AND o.account_id = a.id WHERE a.tenant_id = {t} AND a.email = 'a{a}@t{t}.example' ORDER BY o.id LIMIT 20"),
    "20 accounts, a count for each": ("member", "{{ account(order_by: {{id: asc}}, limit: 20, where: {{id: {{_gte: {a}}}}}) {{ id orders_aggregate {{ aggregate {{ count }} }} }} }}",
        "SELECT a.id, (SELECT count(*) FROM orders o WHERE o.tenant_id = {t} AND o.account_id = a.id) FROM (SELECT id FROM account WHERE tenant_id = {t} AND id >= {a} ORDER BY id LIMIT 20) a"),
    "Lines of a product": ("member", "{{ line(where: {{product: {{_eq: {p}}}}}, order_by: {{order_id: desc}}, limit: 20) {{ order_id number order {{ status }} }} }}",
        "SELECT l.order_id, l.number, (SELECT status FROM orders o WHERE o.tenant_id = {t} AND o.id = l.order_id) FROM (SELECT * FROM line WHERE tenant_id = {t} AND product = {p} ORDER BY order_id DESC LIMIT 20) l"),
    "Count of a status": ("member", '{{ orders_aggregate(where: {{status: {{_eq: "open"}}}}) {{ aggregate {{ count }} }} }}',
        "SELECT count(*) FROM orders WHERE tenant_id = {t} AND status = 'open'"),
    "Newest 20 a rule allows": ("regional", "{{ orders(order_by: [{{placed_at: desc}}, {{id: desc}}], limit: 20) {{ id account {{ name }} }} }}",
        "SELECT o.id, a.name FROM orders o JOIN account a ON a.tenant_id = {t} AND a.id = o.account_id AND a.region = 3 WHERE o.tenant_id = {t} ORDER BY placed_at DESC, o.id DESC LIMIT 20"),
}
WRITES = {
    "An order with three lines": ('mutation {{ insert_orders_one(object: {{id: {new}, account_id: {a}, status: "open", placed_at: "2026-12-02", total: 5, lines: {{data: [{{number: 1, product: 1, quantity: 1}}, {{number: 2, product: 2, quantity: 1}}, {{number: 3, product: 3, quantity: 1}}]}}}}) {{ id }} }}',
        "WITH o AS (INSERT INTO orders VALUES ({t}, {new} + 1000, {a}, 'open', '2026-12-02', 5) RETURNING id) INSERT INTO line SELECT {t}, o.id, i, i, 1 FROM o, generate_series(1, 3) i"),
    "A status changed": ('mutation {{ update_orders(where: {{id: {{_eq: {n}}}}}, _set: {{status: "returned"}}) {{ affected_rows }} }}',
        "UPDATE orders SET status = 'returned' WHERE tenant_id = {t} AND id = {n}"),
    "An order removed with its lines": ("mutation {{ delete_line(where: {{order_id: {{_eq: {new}}}}}) {{ affected_rows }} delete_orders(where: {{id: {{_eq: {new}}}}}) {{ affected_rows }} }}",
        "WITH l AS (DELETE FROM line WHERE tenant_id = {t} AND order_id = {new} + 1000) DELETE FROM orders WHERE tenant_id = {t} AND id = {new} + 1000"),
}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--orders", type=int, default=20_000_000)
    parser.add_argument("--keep")
    parser.add_argument("--on")
    parser.add_argument("--plans", choices=("auto", "force_custom_plan"), default="auto")
    parser.add_argument("--bin", default=str(ROOT / "zig-out/bin"))
    given = parser.parse_args()
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        db = given.on or given.keep or "large-" + secrets.token_hex(4)
        if not given.on:
            replay.docker("run", "-d", "--name", db, "--memory", "3g", "--shm-size", "1g", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + PASSWORD,
                          replay.POSTGRES, "-c", "shared_buffers=768MB", "-c", "wal_level=minimal", "-c", "max_wal_senders=0", "-c", "max_wal_size=8GB",
                          "-c", "shared_preload_libraries=pg_stat_statements", "-c", "effective_cache_size=2GB", "-c", "random_page_cost=1.1", "-c", "jit=off")
            if not given.keep:
                scope.callback(replay.docker, "rm", "-f", "-v", db)
        replay.wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0, "PostgreSQL")
        port = replay.port(db, 5432)

        def psql(sql, seconds=60):
            done = subprocess.run(["docker", "exec", "-i", db, "psql", "-qAt", "-v", "ON_ERROR_STOP=1", "-U", "pggql"], input=sql, capture_output=True, text=True, timeout=seconds)
            assert done.returncode == 0, (sql[:500], done.stderr)
            return done.stdout.strip()

        if not given.on:
            began = time.monotonic()
            psql(SEED.format(orders=given.orders, tenants=TENANTS, others=TENANTS - 1), 7200)
            print(f"loaded in {time.monotonic() - began:.0f} s", flush=True)
        psql(f"ALTER ROLE pggql SET plan_cache_mode = {given.plans}")
        print("size", psql("SELECT pg_size_pretty(pg_database_size(current_database())) || ', rows ' || (SELECT sum(reltuples)::bigint FROM pg_class WHERE relname IN ('orders', 'line', 'account'))"), flush=True)

        def write(name, value):
            (directory / name).write_text(json.dumps(value))
            return directory / name

        manifest = write("tenancy.json", {"project": "large", "isolation": "shared", "shared": {"target": "main", "epoch": 1, "column": "tenant_id"},
                                          "registered": {"issuer": "i", "table": "membership", "column": "subject", "tenant": "tenant_id", "roles": ["member", "regional"]}})
        targets = write("targets.json", {"main": {"host": "127.0.0.1", "port": int(port), "user": "pggql", "database": "pggql"}})
        subprocess.run([given.bin + "/pg-gql", "setup", manifest, targets], check=True, capture_output=True, env=dict(os.environ, PGPASSWORD=PASSWORD))
        key, listen = secrets.token_hex(32), replay.free_port()
        log = scope.enter_context(tempfile.TemporaryFile("w+"))
        process = subprocess.Popen([given.bin + "/pg-gql-server"], stdout=log, stderr=log, env=dict(
            {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}, PG_GQL_DB_PORT=port, PG_GQL_DB_PASSWORD=PASSWORD, PG_GQL_DB_NAME="pggql",
            PG_GQL_ADMIN_SECRET=secrets.token_hex(32), PG_GQL_LISTEN_HOST="127.0.0.1", PG_GQL_LISTEN_PORT=listen, PG_GQL_TENANCY_PATH=str(manifest), PG_GQL_CURSOR_KEYS="k" * 40,
            PG_GQL_METADATA_FILE=str(write("metadata.json", DESCRIBED)), PG_GQL_JWT_PROVIDERS=json.dumps([{"issuer": "i", "audience": "a", "hs256_key": key}])))
        scope.callback(process.wait, timeout=30)
        scope.callback(process.kill)
        try:
            replay.wait(lambda: replay.http_ok(f"http://127.0.0.1:{listen}/readyz"), "server")
        except RuntimeError:
            log.seek(0)
            raise AssertionError(log.read()[-2000:])

        def ask(tenant, query, role="member"):
            token = signed(key, f"p{tenant}", role)
            began = time.monotonic()
            answer = replay.post(f"http://127.0.0.1:{listen}/v1/graphql", {"query": query}, {"authorization": "Bearer " + token})["body"]
            assert "errors" not in answer, (query, answer)
            return answer["data"], (time.monotonic() - began) * 1000

        def cost(what):
            """What `what` returns, and the blocks and milliseconds its statements took of the database."""
            psql("SELECT pg_stat_statements_reset()")
            answer = what()
            blocks, spent = psql("SELECT coalesce(sum(shared_blks_hit + shared_blks_read + temp_blks_written), 0), round(coalesce(sum(total_exec_time), 0)::numeric, 1) FROM pg_stat_statements WHERE query NOT LIKE '%pg_stat_statements%'").split("|")
            return answer, int(blocks), float(spent)

        def values(tenant, turn):
            orders, accounts = (int(one) for one in psql(f"SELECT orders, accounts FROM org WHERE id = {tenant}").split("|"))
            return {"t": tenant, "n": 1 + (orders * (turn * 2 + 1)) // 11, "a": 1 + (accounts * (turn + 1)) // 7, "p": (turn * 1291 + 17) % 10000,
                    "d": f"202{4 + turn % 3}-0{1 + turn}-15", "new": orders + 1 + turn}

        over = []
        for title, (role, query, sql) in READS.items():
            # From its sixth run a prepared statement has one plan for every tenant.
            for turn in range(6):
                ask(777, query.format(**values(777, turn % 5)), role)
            for whose, tenant in (("small", 777), ("large", 1)):
                engine, hand, waited, ran = [], [], [], []
                for turn in range(5):
                    at = values(tenant, turn)
                    (_, ms), blocks, spent = cost(lambda: ask(tenant, query.format(**at), role))
                    _, other, _ = cost(lambda: psql(sql.format(**at)))
                    engine.append(blocks), hand.append(other), waited.append(ms), ran.append(spent)
                worst = max(zip(engine, hand), key=lambda pair: pair[0] - TIMES * pair[1])
                print(f"{title:34} {whose:6} blocks {sorted(engine)[2]:>8} by hand {sorted(hand)[2]:>8}  {sorted(ran)[2]:>8} ms in PostgreSQL, worst answer {max(waited):.0f} ms", flush=True)
                if worst[0] > SPARE + TIMES * worst[1]:
                    over.append((title, whose, *worst))
        for title, (query, sql) in WRITES.items():
            for whose, tenant in (("small", 777), ("large", 1)):
                at = values(tenant, 1)
                (_, ms), blocks, spent = cost(lambda: ask(tenant, query.format(**at)))
                _, other, _ = cost(lambda: psql(sql.format(**at)))
                print(f"{title:34} {whose:6} blocks {blocks:>8} by hand {other:>8}  {spent:>8} ms in PostgreSQL, answer {ms:.0f} ms", flush=True)
                if blocks > SPARE + TIMES * other:
                    over.append((title, whose, blocks, other))

        # Pages by cursor cost the same however far one has gone.
        for whose, tenant in (("small", 777), ("large", 1)):
            after, depths = None, []
            for _ in range(30):
                query = "{ orders_page(first: 100, order_by: {id: asc}%s) { items { id } nextCursor } }" % (f", after: {json.dumps(after)}" if after else "")
                (found, _), blocks, _ = cost(lambda: ask(tenant, query))
                after = found["orders_page"]["nextCursor"]
                depths.append(blocks)
            print(f"{'Pages of 100, the 2nd to the 30th':34} {whose:6} blocks {min(depths[1:])} to {max(depths[1:])}", flush=True)
            if max(depths[1:]) > SPARE + TIMES * min(depths[1:]):
                over.append(("pages", whose, *depths))
        assert not over, "read far more than SQL by hand: " + "; ".join(map(str, over))
    print("a large database passed: nothing read more than twice what SQL by hand does")


if __name__ == "__main__":
    main()
