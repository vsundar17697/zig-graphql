"""One isolation model per project (G2.11): chosen at setup, written into each
database, deciding where migrations go, and refusing every way of changing it.
Run `zig build` first."""
import base64
import contextlib
import hmac
import hashlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "replay"))
from replay import POSTGRES, docker, free_port, http_ok, port, post, wait  # noqa: E402

BIN = Path(__file__).resolve().parents[2] / "zig-out/bin"
FIRST = "CREATE TABLE orders (id integer PRIMARY KEY, sku text NOT NULL);\n"
SECOND = "ALTER TABLE orders ADD COLUMN note text;\nCREATE INDEX orders_sku ON orders (sku);\n"


def main():
    clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        password = secrets.token_hex(24)
        child = dict(os.environ, POSTGRES_PASSWORD=password)
        db = subprocess.run(["docker", "run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                             "-e", "POSTGRES_PASSWORD", POSTGRES], env=child, check=True,
                            capture_output=True, text=True).stdout.strip()
        scope.callback(docker, "rm", "-f", "-v", db)
        wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0, "PostgreSQL")
        database_port = int(port(db, 5432))

        def psql(sql, database="pggql", ok=True):
            done = subprocess.run(["docker", "exec", db, "psql", "-q", "-t", "-A", "-v", "ON_ERROR_STOP=1", "-h", "127.0.0.1",
                                   "-U", "pggql", "-d", database, "-c", sql], capture_output=True, text=True, timeout=60)
            assert (done.returncode == 0) == ok, (sql, done.stdout, done.stderr)
            return done.stdout.strip() if ok else done.stderr

        def create(*names):
            for name in names:
                psql("CREATE DATABASE " + name)

        def write(name, value):
            path = directory / name
            path.parent.mkdir(exist_ok=True)
            path.write_text(value if isinstance(value, str) else json.dumps(value))
            return path

        def targets(name, **databases):
            return write(name, {target: {"host": "127.0.0.1", "port": database_port, "user": "pggql", "database": database}
                                for target, database in databases.items()})

        def manifest(name, isolation, tenants, project="shop", serves=None, **more):
            value = {"project": project, "tenants": [dict({"epoch": 1}, **tenant) for tenant in tenants],
                     "members": [{"issuer": "i", "subject": "s", "tenant": tenants[0]["id"] if tenants else "a", "roles": ["user"]}], **more}
            if isolation:
                value["isolation"] = isolation
            if serves:
                value["serves"] = serves
            return write(name, value)

        def release(name, *sql):
            for index, text in enumerate(sql, 1):
                write(f"{name}/{index:04}_step.sql", text)
            return directory / name

        def start(*args):
            return subprocess.Popen([str(BIN / "pg-gql"), *map(str, args)], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                    text=True, env=dict(clean, PGPASSWORD=password))

        def finish(process):
            out, err = process.communicate(timeout=60)
            try:
                return process.returncode, json.loads(out)
            except ValueError:
                raise AssertionError((process.args, process.returncode, out, err[-3000:]))

        def cli(*args, error=None):
            code, report = finish(start(*args))
            if error:
                assert report.get("error") == error and code != 0, (args, code, report)
            else:
                assert code == 0, (args, code, report)
            return report

        def has_control(database):
            return psql("SELECT to_regclass('pggql_control.project') IS NOT NULL", database) == "t"

        def tables(database, schema):
            return psql(f"SELECT coalesce(string_agg(table_name, ',' ORDER BY table_name), '') FROM information_schema.tables WHERE table_schema = '{schema}'", database)

        north, south = {"id": "north", "target": "db", "schema": "north"}, {"id": "south", "target": "db", "schema": "south"}
        create("shop")
        one = targets("shop.json", db="shop")
        chosen = manifest("schema.json", "schema", [north, south])
        first = release("r1", FIRST)

        # Nothing happens without a choice, or before setup.
        cli("setup", manifest("none.json", None, [north]), one, error="MissingIsolation")
        cli("migrate", chosen, one, first, error="ProjectNotSetUp")
        assert not has_control("shop") and tables("shop", "north") == ""

        # Concurrent setup: one model wins, the other changes nothing.
        other = manifest("database.json", "database", [{"id": "north", "target": "db"}])
        for attempt in range(5):
            create(f"race{attempt}")
            raced = targets(f"race{attempt}.json", db=f"race{attempt}")
            answers = [finish(p) for p in [start("setup", chosen, raced), start("setup", other, raced)]]
            assert sorted(code for code, _ in answers) == [0, 2], answers
            assert [r["error"] for code, r in answers if code] == ["IsolationMismatch"], answers
            create(f"same{attempt}")
            raced = targets(f"same{attempt}.json", db=f"same{attempt}")
            answers = [finish(p) for p in [start("setup", chosen, raced), start("setup", chosen, raced)]]
            assert sorted(r["targets"][0]["locked"] for code, r in answers if code == 0) == [False, True], answers

        assert cli("setup", chosen, one)["targets"][0]["locked"] is True
        assert cli("setup", chosen, one)["targets"][0]["locked"] is False
        cli("setup", other, one, error="IsolationMismatch")
        cli("setup", manifest("renamed.json", "schema", [north, south], project="other"), one, error="ProjectMismatch")
        moved = manifest("moved.json", "schema", [dict(north, target="elsewhere")])
        cli("setup", moved, targets("moved-targets.json", elsewhere="shop"), error="TargetMismatch")
        cli("migrate", other, one, first, error="IsolationMismatch")
        for edit in ("UPDATE pggql_control.project SET isolation = 'database'", "DELETE FROM pggql_control.project",
                     "TRUNCATE pggql_control.project"):
            assert "immutable" in psql(edit, "shop", ok=False)
        assert psql("SELECT id || ':' || isolation || ':' || target FROM pggql_control.project", "shop") == "shop:schema:db"

        # Migrations go to each tenant's schema, with a ledger of its own.
        report = cli("migrate", chosen, one, first)
        assert [(t["schema"], t["applied"]) for t in report["targets"]] == [("north", ["0001_step.sql"]), ("south", ["0001_step.sql"])], report
        assert tables("shop", "north") == tables("shop", "south") == "orders" and tables("shop", "public") == ""
        assert all(not t["applied"] for t in cli("migrate", chosen, one, first)["targets"])

        # Two runners apply each step once.
        second = release("r2", FIRST, SECOND)
        answers = [finish(p) for p in [start("migrate", chosen, one, second), start("migrate", chosen, one, second)]]
        assert [code for code, _ in answers] == [0, 0], answers
        assert sorted(sum((t["applied"] for _, r in answers for t in r["targets"]), [])) == ["0002_step.sql"] * 2, answers
        assert psql("SELECT count(*) FROM pggql_control.ledger", "shop") == "4"

        # A tenant added mid-rollout starts from the first step. What the schemas
        # share runs once in the database, and every tenant records it.
        create("grown")
        grown = targets("grown.json", db="grown")
        east = {"id": "east", "target": "db", "schema": "east"}
        shared = "-- pg-gql: once\nCREATE TABLE public.currency (code text PRIMARY KEY);\nINSERT INTO public.currency VALUES ('EUR');\n"
        uses = "CREATE TABLE price (id int PRIMARY KEY, currency text REFERENCES public.currency);\n"
        steps = release("shared_steps", FIRST, shared, uses)
        pair_of = manifest("two.json", "schema", [north, south])
        cli("setup", pair_of, grown)
        cli("migrate", pair_of, grown, steps)
        assert psql("SELECT count(*) FROM public.currency", "grown") == "1"
        trio = manifest("three.json", "schema", [north, south, east])
        report = cli("migrate", trio, grown, steps)
        assert {t["schema"]: len(t["applied"]) for t in report["targets"]} == {"north": 0, "south": 0, "east": 3}, report
        assert psql("SELECT count(*) FROM public.currency", "grown") == "1" and tables("grown", "east") == "orders,price"
        assert psql("SELECT count(*) FROM pggql_control.ledger WHERE name = '0002_step.sql'", "grown") == "3"
        # A shared step is checked like any other, and undone by its last holder.
        changed = release("shared_changed", FIRST, shared.replace("EUR", "USD"), uses)
        cli("migrate", manifest("west.json", "schema", [dict(east, id="west", schema="west")]), grown, changed, error="ChecksumMismatch")
        assert tables("grown", "west") in ("", "orders") and psql("SELECT count(*) FROM public.currency", "grown") == "1"
        for index, down in enumerate(("DROP TABLE orders;", "DROP TABLE public.currency;", "DROP TABLE price;"), 1):
            write(f"shared_steps/{index:04}_step.down.sql", down)
        cli("rollback", trio, grown, steps, "0001_step.sql")
        assert psql("SELECT to_regclass('public.currency') IS NULL", "grown") == "t"
        assert tables("grown", "east") == tables("grown", "north") == "orders"

        # A release this database cannot be reconciled with changes nothing.
        third = "CREATE TABLE extra (id integer);\n"
        cli("migrate", chosen, one, first, error="OlderRelease")
        cli("migrate", chosen, one, release("edited", FIRST.replace("text", "varchar"), SECOND, third), error="ChecksumMismatch")
        write("late/0001_step.sql", FIRST), write("late/0002_step.sql", SECOND), write("late/0000_early.sql", third)
        cli("migrate", chosen, one, directory / "late", error="OutOfOrderMigration")
        # One tenant's bad ledger stops the others too.
        psql("UPDATE pggql_control.ledger SET sha256 = 'x' WHERE scope = 'south' AND name = '0001_step.sql'", "shop")
        cli("migrate", chosen, one, release("r3", FIRST, SECOND, third), error="ChecksumMismatch")
        assert "extra" not in tables("shop", "north")
        psql("DELETE FROM pggql_control.ledger WHERE scope = 'south'; DROP TABLE south.orders", "shop")
        # A step that fails leaves no trace and resumes.
        psql("CREATE TABLE south.blocker (id int)", "shop")
        broken = release("broken", FIRST, SECOND, "CREATE TABLE blocker (id int);\n")
        cli("migrate", chosen, one, broken, error="ServerError")
        assert tables("shop", "south") == "blocker,orders" and psql("SELECT count(*) FROM pggql_control.ledger WHERE scope = 'south'", "shop") == "2"
        psql("DROP TABLE south.blocker", "shop")
        assert [t["applied"] for t in cli("migrate", chosen, one, broken)["targets"]] == [[], ["0003_step.sql"]]
        committed = release("committed", FIRST, SECOND, "CREATE TABLE blocker (id int);\n", "CREATE TABLE half (id int); COMMIT;\n")
        cli("migrate", chosen, one, committed, error="NontransactionalMigration")
        assert psql("SELECT count(*) FROM pggql_control.ledger WHERE name = '0004_step.sql'", "shop") == "0"

        # A database per tenant: each database is migrated, none shares an identity.
        create("north_db", "south_db")
        apart = manifest("apart.json", "database", [{"id": "north", "target": "n"}, {"id": "south", "target": "s"}])
        pair = targets("apart-targets.json", n="north_db", s="south_db")
        cli("setup", apart, targets("aliased.json", n="north_db", s="north_db"), error="DuplicateTarget")
        assert not has_control("north_db")
        cli("setup", apart, pair)
        cli("migrate", apart, pair, first)
        assert tables("north_db", "public") == tables("south_db", "public") == "orders"
        # A restore of one tenant's backup over another is noticed.
        subprocess.run(["docker", "exec", db, "sh", "-c", "createdb -U pggql restored && pg_dump -U pggql north_db | psql -q -v ON_ERROR_STOP=1 -U pggql restored"], check=True, stdout=subprocess.DEVNULL)
        swapped = targets("swapped.json", n="north_db", s="restored")
        cli("migrate", apart, swapped, second, error="TargetMismatch")
        assert psql("SELECT count(*) FROM information_schema.columns WHERE table_name = 'orders' AND column_name = 'note'", "north_db") == "0"
        # Shared rows: one history per database, however many tenants.
        create("pooled")
        held = {"shared": {"target": "db", "epoch": 1, "column": "tenant"}}
        together = manifest("shared.json", "shared", [], **held)
        pooled = targets("pooled.json", db="pooled")
        cli("setup", together, pooled)
        assert [t["schema"] for t in cli("migrate", together, pooled, first)["targets"]] == [""]

        # Metadata, imported or edited, has no say.
        metadata = write("metadata.json", {"version": 1, "tables": ["orders"], "isolation": "database"})
        snapshot = directory / "catalog.json"
        base = dict(clean, PG_GQL_DB_PORT=str(database_port), PG_GQL_DB_PASSWORD=password,
                    PG_GQL_ADMIN_SECRET=secrets.token_hex(32), PG_GQL_LISTEN_HOST="127.0.0.1",
                    PG_GQL_JWT_HS256_KEY=secrets.token_hex(32), PG_GQL_JWT_ISSUER="i", PG_GQL_JWT_AUDIENCE="a")
        subprocess.run([str(BIN / "pg-gql-server")], check=True, stderr=subprocess.DEVNULL, timeout=60,
                       env=dict(base, PG_GQL_DB_NAME="shop", PG_GQL_TRACKED_TABLES="north.orders", PG_GQL_EXPORT_SCHEMA_FILE=str(snapshot)))
        cli("bundle", metadata, snapshot, error="UnknownField")

        logical = write("logical.json", {"version": 1, "tables": ["orders"]})

        def serve(database, tenancy=None, refusal=None, **extra):
            listen = free_port()
            env = dict(base, PG_GQL_DB_NAME=database, PG_GQL_LISTEN_PORT=listen, **extra)
            if tenancy:
                env["PG_GQL_TENANCY_PATH"] = str(tenancy)
            log = directory / "server.log"
            with log.open("w") as sink:
                process = subprocess.Popen([str(BIN / "pg-gql-server")], env=env, stdout=subprocess.DEVNULL, stderr=sink)
            try:
                wait(lambda: process.poll() is not None or http_ok("http://127.0.0.1:" + listen + "/readyz"), "server")
                started = process.poll() is None
            finally:
                process.terminate()
                process.wait(timeout=10)
            if refusal:
                assert not started and refusal in log.read_text(), (refusal, started, log.read_text())
            else:
                assert started, log.read_text()

        placed = dict(PG_GQL_METADATA_FILE=str(logical))
        # A tenant is served only once it has run the release it is asked for.
        def released(name, step):
            value = json.loads(manifest(name, "schema", [north, south], serves="north").read_text())
            return write(name, dict(value, release=step))

        serve("shop", released("current.json", "0002_step.sql"), **placed)
        serve("shop", released("ahead.json", "0009_step.sql"), refusal="TenantBehind", **placed)
        served = manifest("served.json", "schema", [north, south], serves="north")
        serve("shop", served, **placed)
        # A global ID names its tenant: the same key elsewhere is another object.
        psql("INSERT INTO north.orders (id, sku) VALUES (901, 'global-id')", "shop")
        identified = write("identified.json", {"version": 1, "tables": ["orders"], "global_ids": [{"table": "orders", "type": "order"}],
                                               "roles": [{"name": "user", "select": [{"collection": "orders", "columns": ["id"], "predicate": {}}]}]})

        def part(value):
            return base64.urlsafe_b64encode(json.dumps(value).encode()).rstrip(b"=").decode()

        signed = part({"alg": "HS256", "typ": "JWT"}) + "." + part({
            "iss": "i", "aud": "a", "sub": "s", "exp": int(time.time()) + 300,
            "https://hasura.io/jwt/claims": {"x-hasura-default-role": "user", "x-hasura-allowed-roles": ["user"]}})
        mac = hmac.new(base["PG_GQL_JWT_HS256_KEY"].encode(), signed.encode(), hashlib.sha256).digest()
        bearer = {"authorization": "Bearer " + signed + "." + base64.urlsafe_b64encode(mac).rstrip(b"=").decode()}
        listen = free_port()
        log = directory / "identified.log"
        with log.open("w") as sink:
            server = subprocess.Popen([str(BIN / "pg-gql-server")], stdout=subprocess.DEVNULL, stderr=sink, env=dict(
                base, PG_GQL_DB_NAME="shop", PG_GQL_LISTEN_PORT=listen, PG_GQL_TENANCY_PATH=str(served), PG_GQL_METADATA_FILE=str(identified)))
        try:
            wait(lambda: server.poll() is not None or http_ok("http://127.0.0.1:" + listen + "/readyz"), "server")
            assert server.poll() is None, log.read_text()

            def ask(query):
                return post("http://127.0.0.1:" + listen + "/v1/graphql", {"query": query}, bearer)["body"]

            def lookup(tenant):
                gid = "g1." + base64.urlsafe_b64encode(json.dumps(["order", tenant, 901]).encode()).decode().rstrip("=")
                return ask('{ orders_by_global_id(globalId: "%s") { id } }' % gid)

            first = ask("{ orders_by_pk(id: 901) { globalId } }")
            assert "data" in first, first
            own = first["data"]["orders_by_pk"]["globalId"]
            assert json.loads(base64.urlsafe_b64decode(own[3:] + "==")) == ["order", "north", 901], own
            assert lookup("north")["data"]["orders_by_global_id"] == {"id": 901}
            assert lookup("south")["errors"][0]["extensions"]["code"] == "invalid-global-id", lookup("south")
        finally:
            server.terminate()
            server.wait(timeout=10)
        psql("DELETE FROM north.orders WHERE id = 901", "shop")
        # No environment setting can change or drop the model.
        serve("shop", refusal="TenancyRequired", PG_GQL_TRACKED_TABLES="north.orders")
        serve("shop", manifest("relabelled.json", "database", [{"id": "north", "target": "db"}], serves="north"), refusal="IsolationMismatch", **placed)
        serve("shop", manifest("stranger.json", "schema", [north], project="other", serves="north"), refusal="ProjectMismatch", **placed)
        serve("shop", manifest("unsaid.json", None, [north], serves="north"), refusal="MissingIsolation", **placed)
        # Nothing says what may be read of tables several tenants share.
        serve("pooled", together, refusal="SharedRowsRequireMetadata", PG_GQL_TRACKED_TABLES="orders")
        # Nor whose a row of this one is.
        serve("pooled", together, refusal="TableWithoutTenant", PG_GQL_METADATA_FILE=str(logical))
        serve("pooled", manifest("listed.json", "shared", [{"id": "a", "target": "db"}], serves="a", **held), refusal="InvalidTenancyManifest",
              PG_GQL_METADATA_FILE=str(logical))
        # Started from a snapshot while the database is away, it still will not
        # use a database that turns out to disagree.
        listen = free_port()
        log = directory / "offline.log"
        docker("pause", db)
        try:
            with log.open("w") as sink:
                offline = subprocess.Popen([str(BIN / "pg-gql-server")], stdout=subprocess.DEVNULL, stderr=sink, env=dict(
                    base, PG_GQL_DB_NAME="shop", PG_GQL_LISTEN_PORT=listen, PG_GQL_TRACKED_TABLES="north.orders",
                    PG_GQL_SCHEMA_FILE=str(snapshot), PG_GQL_DB_CONNECT_TIMEOUT_SECONDS="2"))
            scope.callback(offline.wait, timeout=10)
            scope.callback(offline.terminate)
            wait(lambda: offline.poll() is not None or "listening on" in log.read_text(), "offline server")
            assert offline.poll() is None, log.read_text()
        finally:
            docker("unpause", db)
        answer = post("http://127.0.0.1:" + listen + "/v1/graphql", {"query": "{ north_orders { id } }"},
                      {"x-hasura-admin-secret": base["PG_GQL_ADMIN_SECRET"]})
        assert "north_orders" not in json.dumps(answer["body"].get("data")) and "database refused: TenancyRequired" in log.read_text(), (answer, log.read_text())
        create("never")
        psql("CREATE TABLE orders (id int PRIMARY KEY)", "never")
        serve("never", manifest("never.json", "database", [{"id": "a", "target": "db"}], serves="a"), refusal="ProjectNotSetUp",
              PG_GQL_TRACKED_TABLES="orders")
        serve("restored", manifest("south-serve.json", "database", [{"id": "south", "target": "s"}], serves="south"),
              refusal="TargetMismatch", PG_GQL_TRACKED_TABLES="orders")
        serve("north_db", manifest("north-serve.json", "database", [{"id": "north", "target": "n"}], serves="north"),
              PG_GQL_TRACKED_TABLES="orders")
        # A record from a later release is not guessed at.
        psql("ALTER TABLE pggql_control.project DISABLE TRIGGER immutable; UPDATE pggql_control.project SET format = 2", "south_db")
        cli("migrate", apart, pair, second, error="UnsupportedRecord")
        serve("south_db", manifest("later.json", "database", [{"id": "south", "target": "s"}], serves="south"),
              refusal="UnsupportedRecord", PG_GQL_TRACKED_TABLES="orders")
        serve("north_db", manifest("north-serve.json", "database", [{"id": "north", "target": "n"}], serves="north"), refusal="ReservedSchema", PG_GQL_METADATA_FILE=str(write("control.json", {"version": 1, "tables": ["pggql_control.project"]})))
    print("isolation e2e passed")


if __name__ == "__main__":
    main()
