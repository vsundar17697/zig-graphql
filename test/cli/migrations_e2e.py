"""Migrations and seeds (G3.12): install fresh, adopt a populated database,
upgrade, undo and restore, and the ways each can go wrong. Run `zig build`
first."""
import contextlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "replay"))
from replay import POSTGRES, docker, port, wait  # noqa: E402

BIN = Path(__file__).resolve().parents[2] / "zig-out/bin"
ORDERS = "CREATE TABLE orders (id integer PRIMARY KEY, sku text NOT NULL);\n"
NOTE = "ALTER TABLE orders ADD COLUMN note text;\n"
UNDO_ORDERS, UNDO_NOTE = "DROP TABLE orders;\n", "ALTER TABLE orders DROP COLUMN note;\n"


def main():
    clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        password = secrets.token_hex(24)
        db = subprocess.run(["docker", "run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                             "-e", "POSTGRES_PASSWORD", POSTGRES], env=dict(os.environ, POSTGRES_PASSWORD=password),
                            check=True, capture_output=True, text=True).stdout.strip()
        scope.callback(docker, "rm", "-f", "-v", db)
        wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0, "PostgreSQL")
        database_port = int(port(db, 5432))

        def psql(sql, database):
            return subprocess.run(["docker", "exec", db, "psql", "-q", "-t", "-A", "-v", "ON_ERROR_STOP=1", "-h", "127.0.0.1",
                                   "-U", "pggql", "-d", database, "-c", sql], capture_output=True, text=True,
                                  check=True, timeout=60).stdout.strip()

        def write(name, value):
            path = directory / name
            path.parent.mkdir(exist_ok=True)
            path.write_text(value if isinstance(value, str) else json.dumps(value))
            return path

        def project(database, isolation="database", tenants=("north",)):
            psql(f"CREATE DATABASE {database}", "pggql")
            members = [dict({"id": name, "target": "db", "epoch": 1}, **({"schema": name} if isolation == "schema" else {}))
                       for name in tenants]
            manifest = write(f"{database}-tenancy.json", {"project": database, "isolation": isolation, "tenants": members,
                             "members": [{"issuer": "i", "subject": "s", "tenant": tenants[0], "roles": ["user"]}]})
            targets = write(f"{database}-targets.json", {"db": {"host": "127.0.0.1", "port": database_port,
                                                                "user": "pggql", "database": database}})
            return manifest, targets

        def release(name, **files):
            folder = directory / name
            folder.mkdir()
            for file, text in files.items():
                write(f"{name}/{file.replace('_down', '.down')}.sql", text)
            return folder

        def cli(command, chosen, *args, error=None, code=0):
            done = subprocess.run([str(BIN / "pg-gql"), command, *map(str, chosen), *map(str, args)], capture_output=True,
                                  text=True, timeout=60, env=dict(clean, PGPASSWORD=password))
            report = json.loads(done.stdout)
            if error:
                assert done.returncode != 0 and report.get("error") == error, (command, done.returncode, report, done.stderr[-800:])
            else:
                assert done.returncode == code, (command, done.returncode, report, done.stderr[-800:])
            return report

        def applied(report):
            return [target["applied"] for target in report["targets"]]

        def columns(database, schema="public", table="orders"):
            return psql("SELECT coalesce(string_agg(column_name, ',' ORDER BY ordinal_position), '') FROM "
                        f"information_schema.columns WHERE table_schema = '{schema}' AND table_name = '{table}'", database)

        old = release("old", **{"0001_orders": ORDERS, "0001_orders_down": UNDO_ORDERS})
        new = release("new", **{"0001_orders": ORDERS, "0001_orders_down": UNDO_ORDERS,
                                "0002_note": NOTE, "0002_note_down": UNDO_NOTE})

        # A fresh install, then an upgrade, per tenant schema.
        fresh = project("fresh", "schema", ("north", "south"))
        cli("migrations", fresh, old, error="ProjectNotSetUp")
        cli("setup", fresh)
        report = cli("migrations", fresh, old, code=2)
        assert not report["current"] and [t["pending"] for t in report["targets"]] == [["0001_orders.sql"]] * 2, report
        assert applied(cli("migrate", fresh, old)) == [["0001_orders.sql"]] * 2
        assert applied(cli("migrate", fresh, new)) == [["0002_note.sql"]] * 2
        assert cli("migrations", fresh, new)["current"]
        assert columns("fresh", "north") == columns("fresh", "south") == "id,sku,note"
        # An older release neither migrates nor undoes what it does not know.
        assert {t["problem"] for t in cli("migrations", fresh, old, code=2)["targets"]} == {"OlderRelease"}
        cli("rollback", fresh, old, "none", error="OlderRelease")

        # Undo, newest first, and apply again.
        assert applied(cli("rollback", fresh, new, "0001_orders.sql")) == [["0002_note.sql"]] * 2
        assert columns("fresh", "south") == "id,sku"
        assert applied(cli("rollback", fresh, new, "none")) == [["0001_orders.sql"]] * 2
        assert columns("fresh", "north") == ""
        assert applied(cli("migrate", fresh, new)) == [["0001_orders.sql", "0002_note.sql"]] * 2
        one_way = release("one_way", **{"0001_orders": ORDERS, "0001_orders_down": UNDO_ORDERS, "0002_note": NOTE})
        cli("rollback", fresh, one_way, "none", error="IrreversibleMigration")
        assert columns("fresh", "north") == "id,sku,note", "nothing is undone unless all of it can be"
        cli("migrate", fresh, release("orphan", **{"0009_gone_down": "SELECT 1;\n"}), error="OrphanedDownMigration")

        # A populated database is adopted without running what it already holds.
        kept = project("kept")
        psql(ORDERS + "INSERT INTO orders VALUES (1, 'a'), (2, 'b');", "kept")
        cli("setup", kept)
        cli("migrate", kept, new, error="ServerError")
        cli("baseline", kept, new, "0003_missing.sql", error="UnknownMigration")
        assert applied(cli("baseline", kept, new, "0001_orders.sql")) == [["0001_orders.sql"]]
        assert applied(cli("migrate", kept, new)) == [["0002_note.sql"]]
        cli("baseline", kept, new, "0002_note.sql", error="AlreadyMigrated")
        assert psql("SELECT count(*) FROM orders", "kept") == "2"

        # A seed applies whole or not at all, and once.
        partial = release("partial", **{"0001_rows": "INSERT INTO orders (id, sku) VALUES (10, 'c');\n"
                                                     "INSERT INTO orders (id, sku) VALUES (1, 'duplicate');\n"})
        cli("seed", kept, partial, error="ServerError")
        assert psql("SELECT count(*) FROM orders", "kept") == "2"
        seeds = release("seeds", **{"0001_rows": "INSERT INTO orders (id, sku) VALUES (10, 'c');\n"})
        assert applied(cli("seed", kept, seeds)) == [["0001_rows.sql"]]
        assert applied(cli("seed", kept, seeds)) == [[]]
        write("seeds/0001_rows.sql", "INSERT INTO orders (id, sku) VALUES (11, 'd');\n")
        cli("seed", kept, seeds, error="ChecksumMismatch")
        assert psql("SELECT count(*) FROM orders", "kept") == "3"
        assert cli("migrations", kept, new)["current"], "seeds are not migrations"

        # A held lock makes a migration give up, not queue readers behind it.
        third = release("third", **{"0001_orders": ORDERS, "0002_note": NOTE,
                                    "0003_more": "ALTER TABLE orders ADD COLUMN more text;\n"})
        holder = subprocess.Popen(["docker", "exec", "-i", db, "psql", "-q", "-h", "127.0.0.1", "-U", "pggql", "-d", "kept"],
                                  stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, text=True)
        scope.callback(holder.wait, timeout=30)
        scope.callback(holder.stdin.close)
        holder.stdin.write("BEGIN; LOCK TABLE orders IN ACCESS SHARE MODE;\n")
        holder.stdin.flush()
        wait(lambda: psql("SELECT count(*) FROM pg_locks WHERE relation = 'orders'::regclass AND granted", "kept") != "0", "lock held")
        started = time.monotonic()
        cli("migrate", kept, third, error="ServerError")
        assert 4 < time.monotonic() - started < 30
        assert columns("kept") == "id,sku,note" and cli("migrations", kept, third, code=2)["targets"][0]["pending"] == ["0003_more.sql"]
        holder.stdin.write("COMMIT;\n")
        holder.stdin.flush()
        assert applied(cli("migrate", kept, third)) == [["0003_more.sql"]]

        # DDL that cannot run in a transaction changes nothing and says so.
        online = release("online", **{"0001_orders": ORDERS, "0002_note": NOTE,
                                      "0003_more": "ALTER TABLE orders ADD COLUMN more text;\n",
                                      "0004_index": "CREATE INDEX CONCURRENTLY orders_sku ON orders (sku);\n"})
        cli("migrate", kept, online, error="ServerError")
        assert psql("SELECT count(*) FROM pg_indexes WHERE indexname = 'orders_sku'", "kept") == "0"
        assert cli("migrations", kept, online, code=2)["targets"][0]["pending"] == ["0004_index.sql"]

        # A dump restores with its history, checksums and lock.
        psql("CREATE DATABASE restored", "pggql")
        dump = subprocess.run(["docker", "exec", db, "pg_dump", "-h", "127.0.0.1", "-U", "pggql", "-d", "kept"],
                              capture_output=True, text=True, check=True, timeout=60).stdout
        subprocess.run(["docker", "exec", "-i", db, "psql", "-q", "-v", "ON_ERROR_STOP=1", "-h", "127.0.0.1", "-U", "pggql",
                        "-d", "restored"], input=dump, text=True, check=True, stdout=subprocess.DEVNULL, timeout=60)
        restored = (kept[0], write("restored-targets.json", {"db": {"host": "127.0.0.1", "port": database_port,
                                                                   "user": "pggql", "database": "restored"}}))
        report = cli("migrations", restored, third)
        assert report["current"] and report["targets"][0]["applied"] == ["0001_orders.sql", "0002_note.sql", "0003_more.sql"], report
        assert psql("SELECT count(*) FROM orders", "restored") == "3"
        assert applied(cli("seed", restored, release("same_seed", **{"0001_rows": "INSERT INTO orders (id, sku) VALUES (10, 'c');\n"}))) == [[]]
    print("migrations and seeds passed")


if __name__ == "__main__":
    main()
