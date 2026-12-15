"""Database events (G5.04): what is installed, what a server refuses to serve
without, and what an outage, a rollback or a second tenant does to the events.
`capture_compare.py` checks what is captured against v2.

    zig build && python3 test/event/capture_e2e.py
"""
import contextlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test", "test/replay"):
    sys.path.insert(0, str(ROOT / directory))
from bind import bind  # noqa: E402
import replay  # noqa: E402

BIN = ROOT / "zig-out/bin"
SEED = """CREATE TABLE todo (id serial PRIMARY KEY, secret_note text, title text NOT NULL);
CREATE ROLE writer LOGIN PASSWORD 'writer';
GRANT INSERT, UPDATE, DELETE, SELECT ON todo TO writer;
GRANT USAGE ON SEQUENCE todo_id_seq TO writer;
GRANT CREATE ON SCHEMA public TO writer;"""


def trigger(**operations):
    return dict({"name": "changed", "table": "todo"}, **operations)


def main():
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        password = secrets.token_hex(16)
        db = replay.docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                           "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(replay.docker, "rm", "-f", "-v", db)
        replay.wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]
                                           ).returncode == 0, "database startup")
        db_port = replay.port(db, 5432)

        def psql(sql, database="app", user="pggql", fails=None):
            role = ["-U", user, "-d", database] if user == "pggql" else ["-d", f"postgresql://{user}:{user}@127.0.0.1/{database}"]
            done = subprocess.run(["docker", "exec", "-i", db, "psql", "-qAt", "-v", "ON_ERROR_STOP=1", *role],
                                  input=sql, capture_output=True, text=True, timeout=60)
            if fails:
                assert done.returncode != 0 and fails in done.stderr, (sql, done.stderr)
            else:
                assert done.returncode == 0, (sql, done.stderr)
            return done.stdout.strip()

        def events(database="app"):
            text = psql("SELECT json_build_array(scope, trigger_name, table_name, op, old, new, session) "
                        "FROM pggql_control.event ORDER BY sequence", database)
            psql("DELETE FROM pggql_control.event", database)
            return [json.loads(line) for line in text.splitlines()]

        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        environment = dict(clean, PG_GQL_DB_PORT=db_port, PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app",
                           PG_GQL_ADMIN_SECRET=secrets.token_hex(32), PG_GQL_LISTEN_HOST="127.0.0.1")
        psql("CREATE DATABASE app", "pggql")
        psql(SEED)
        bind("app", "127.0.0.1", db_port, "pggql", password)
        targets = directory / "targets.json"
        targets.write_text(json.dumps({"main": {"host": "127.0.0.1", "port": int(db_port), "user": "pggql", "database": "app"}}))
        migrations = directory / "migrations"
        migrations.mkdir()

        def metadata(name, *triggers, **more):
            path = directory / name
            path.write_text(json.dumps(dict({"version": 1, "tables": ["todo"], "event_triggers": list(triggers),
                                             "column_names": {"todo": {"secret_note": "note"}}}, **more)))
            return path

        def cli(*args, fails=None):
            done = subprocess.run([str(a) for a in (BIN / "pg-gql", *args)], capture_output=True, text=True, timeout=60,
                                  env=dict(clean, PGPASSWORD=password))
            report = json.loads(done.stdout)
            assert (done.returncode != 0 and report.get("error") == fails) if fails else done.returncode == 0, \
                (args, done.returncode, report, done.stderr[-1500:])
            return report

        catalog = directory / "catalog.json"
        plain = metadata("plain.json")
        done = subprocess.run([BIN / "pg-gql-server"], env=dict(environment, PG_GQL_METADATA_FILE=str(plain),
                              PG_GQL_EXPORT_SCHEMA_FILE=str(catalog)), capture_output=True, timeout=60)
        assert done.returncode == 0, done.stderr

        first = metadata("first.json", trigger(insert={"payload": ["id", "note"]}, update={"columns": ["note"]}, delete={}))

        def start(file):
            chosen = replay.free_port()
            log = open(directory / "server.log", "w+")
            scope.callback(log.close)
            process = subprocess.Popen([BIN / "pg-gql-server"], stdout=subprocess.DEVNULL, stderr=log,
                                       env=dict(environment, PG_GQL_METADATA_FILE=str(file), PG_GQL_LISTEN_PORT=chosen))
            scope.callback(process.wait, timeout=30)
            scope.callback(process.kill)
            return process, "http://127.0.0.1:" + chosen, directory / "server.log"

        def refused(file, why):
            process, _, log = start(file)
            assert process.wait(timeout=30) != 0 and why in log.read_text(), (why, log.read_text()[-1500:])

        def serving(file):
            process, url, log = start(file)
            try:
                replay.wait(lambda: process.poll() is None and replay.http_ok(url + "/readyz"), "server")
            except RuntimeError:
                raise AssertionError(log.read_text()[-2000:])
            return process, url

        def stop(process):
            process.kill()
            process.wait()

        # A declaration nothing captures is not served.
        refused(first, "EventTriggerMissing")
        cli("event-triggers", first, catalog, migrations, "0001_events")
        cli("event-triggers", first, catalog, migrations, "0001_events", fails="PathAlreadyExists")
        cli("migrate", ROOT / "test/fixtures/project.json", targets, migrations)

        # Capture needs no server: an outage of everything but the database loses
        # nothing. A role that may write the table needs nothing of the events.
        psql("INSERT INTO todo (secret_note, title) VALUES ('n', 't')", user="writer")
        psql("UPDATE todo SET title = 'u'", user="writer")
        psql("UPDATE todo SET secret_note = 'm'", user="writer")
        psql("BEGIN; DELETE FROM todo; ROLLBACK", user="writer")
        psql("DELETE FROM todo", user="writer")
        row = {"id": 1, "secret_note": "m", "title": "u"}
        assert events() == [["public", "changed", "todo", "INSERT", None, {"id": 1, "secret_note": "n"}, None],
                            ["public", "changed", "todo", "UPDATE", dict(row, secret_note="n"), row, None],
                            ["public", "changed", "todo", "DELETE", row, None, None]]
        psql("SELECT * FROM pggql_control.event", user="writer", fails="permission denied")
        psql("INSERT INTO pggql_control.event (scope) VALUES ('x')", user="writer", fails="permission denied")
        # Nor can it put the function on a table of its own to invent events.
        psql("CREATE TABLE forged (id int); CREATE TRIGGER t AFTER INSERT ON forged FOR EACH ROW "
             "EXECUTE FUNCTION pggql_event_changed_insert()", user="writer", fails="permission denied for function")

        # Every row of a bulk write is an event, in the write's own transaction.
        psql("INSERT INTO todo (title) SELECT i::text FROM generate_series(1, 5000) i")
        psql("UPDATE todo SET secret_note = 'bulk'")
        psql("UPDATE todo SET secret_note = 'bulk'")
        assert [e[3] for e in events()] == ["INSERT"] * 5000 + ["UPDATE"] * 5000

        # A column added later is in the payload, and breaks no write.
        psql("ALTER TABLE todo ADD COLUMN extra json")
        psql("INSERT INTO todo (title, extra) VALUES ('j', '{}'); DELETE FROM todo WHERE title = 'j'")
        assert events()[-1][4]["extra"] == {}
        psql("ALTER TABLE todo DROP COLUMN extra; DELETE FROM todo")
        events()

        management = replay.free_port()
        environment["PG_GQL_MANAGEMENT_PORT"] = management
        process, _ = serving(first)
        del environment["PG_GQL_MANAGEMENT_PORT"]

        def drift():
            request = urllib.request.Request(f"http://127.0.0.1:{management}/revision",
                                             headers={"x-hasura-admin-secret": environment["PG_GQL_ADMIN_SECRET"]})
            with urllib.request.urlopen(request, timeout=20) as response:
                return json.load(response)["drift"]

        assert drift() == "none", drift()
        # A trigger that stops capturing is drift the monitor is told of.
        for break_it, mend in (
                ("ALTER TABLE todo DISABLE TRIGGER pggql_event_changed_update",
                 "ALTER TABLE todo ENABLE TRIGGER pggql_event_changed_update"),
                ("ALTER TRIGGER pggql_event_changed_delete ON todo RENAME TO other",
                 "ALTER TRIGGER other ON todo RENAME TO pggql_event_changed_delete")):
            psql(break_it)
            assert drift() == "breaking", break_it
            psql(mend)
            assert drift() == "none", mend
        stop(process)

        psql("ALTER TABLE todo DISABLE TRIGGER pggql_event_changed_update")
        refused(first, "EventTriggerDisabled")
        psql("ALTER TABLE todo ENABLE TRIGGER pggql_event_changed_update")
        original = psql("SELECT pg_get_functiondef('pggql_event_changed_insert'::regproc)")
        psql(original.replace("RETURN NULL;", "RETURN NEW;"))
        refused(first, "EventTriggerStale")
        psql(original)

        # A changed declaration is a new migration. Until it has run, the new
        # release does not start; while it runs, the old one keeps serving.
        second = metadata("second.json", trigger(insert={}))
        refused(second, "EventTriggerStale")
        process, _ = serving(first)
        cli("event-triggers", second, catalog, migrations, "0002_events", "--previous", first)
        cli("migrate", ROOT / "test/fixtures/project.json", targets, migrations)
        psql("INSERT INTO todo (title) VALUES ('two'); UPDATE todo SET secret_note = 'x'; DELETE FROM todo")
        assert [(e[3], sorted(e[5])) for e in events()] == [("INSERT", ["id", "secret_note", "title"])]
        stop(process)
        # Nor the earlier release, whose triggers are gone.
        refused(first, "EventTriggerStale")
        refused(metadata("third.json", trigger(delete={})), "EventTriggerMissing")
        # Nothing declared for it and still installed, beside one that is: it
        # would capture what nothing delivers.
        # As long, and as punctuated, as v2 lets a name be.
        hyphenated = "send-email_" + "x" * 31
        other = dict(trigger(delete={}), name=hyphenated)
        cli("event-triggers", metadata("both.json", trigger(insert={}), other), catalog, migrations, "0003_events",
            "--previous", second)
        cli("migrate", ROOT / "test/fixtures/project.json", targets, migrations)
        refused(second, "EventTriggerStale")
        process, _ = serving(directory / "both.json")
        events()
        psql("INSERT INTO todo (title) VALUES ('three'); DELETE FROM todo")
        assert [(e[1], e[3]) for e in events()] == [("changed", "INSERT"), (hyphenated, "DELETE")]
        stop(process)
        cli("rollback", ROOT / "test/fixtures/project.json", targets, migrations, "0002_events.sql")
        process, _ = serving(second)
        stop(process)

        # Rolling back puts the earlier triggers back.
        cli("rollback", ROOT / "test/fixtures/project.json", targets, migrations, "0001_events.sql")
        process, _ = serving(first)
        stop(process)
        psql("INSERT INTO todo (title) VALUES ('back'); DELETE FROM todo")
        assert [e[3] for e in events()] == ["INSERT", "DELETE"]
        cli("rollback", ROOT / "test/fixtures/project.json", targets, migrations, "none")
        assert psql("SELECT count(*) FROM pg_trigger WHERE tgname LIKE 'pggql%'") == "0"
        assert psql("SELECT count(*) FROM pg_proc WHERE proname LIKE 'pggql\\_event%'") == "0"

        for broken in (trigger(), trigger(insert={"columns": ["title"]}), trigger(update={"columns": []}),
                       trigger(update={"columns": ["secret_note"]}), trigger(insert={"payload": ["nothing"]}),
                       dict(trigger(insert={}), name="no spaces"), dict(trigger(insert={}), name="x" * 43),
                       dict(trigger(insert={}), name="-leading"),
                       dict(trigger(insert={}), retention_hours=0),
                       dict(trigger(insert={}), table="nothing")):
            cli("event-triggers", metadata("broken.json", broken), catalog, migrations, "0009_broken", fails="InvalidEventTrigger")
        assert not (migrations / "0009_broken.sql").exists()

        # One script serves every tenant schema, and an event says whose it is.
        psql("CREATE DATABASE tenants", "pggql")
        manifest = directory / "tenancy.json"
        manifest.write_text(json.dumps({"project": "shop", "isolation": "schema", "tenants": [
            {"id": name, "target": "db", "epoch": 1, "schema": name} for name in ("north", "south")],
            "members": [{"issuer": "i", "subject": "s", "tenant": "north", "roles": ["user"]}]}))
        shared = directory / "shared.json"
        shared.write_text(json.dumps({"db": {"host": "127.0.0.1", "port": int(db_port), "user": "pggql", "database": "tenants"}}))
        cli("setup", manifest, shared)
        releases = directory / "tenant_migrations"
        releases.mkdir()
        (releases / "0001_todo.sql").write_text("CREATE TABLE todo (id serial PRIMARY KEY, secret_note text, title text NOT NULL);\n")
        cli("event-triggers", first, catalog, releases, "0002_events")
        cli("migrate", manifest, shared, releases)
        psql("INSERT INTO north.todo (title) VALUES ('n'); INSERT INTO south.todo (title) VALUES ('s')", "tenants")
        found = events("tenants")
        assert [(e[0], e[5]["id"]) for e in found] == [("north", 1), ("south", 1)], found

        # A tenant's server checks its own schema's triggers, not another's.
        served = directory / "north.json"
        served.write_text(json.dumps(dict(json.loads(manifest.read_text()), serves="north")))
        environment.update(PG_GQL_DB_NAME="tenants", PG_GQL_TENANCY_PATH=str(served), PG_GQL_JWT_HS256_KEY=secrets.token_hex(32),
                           PG_GQL_JWT_ISSUER="i", PG_GQL_JWT_AUDIENCE="a")
        psql("ALTER TABLE south.todo DISABLE TRIGGER pggql_event_changed_insert", "tenants")
        process, _ = serving(first)
        stop(process)
        psql("ALTER TABLE north.todo DISABLE TRIGGER pggql_event_changed_insert", "tenants")
        refused(first, "EventTriggerDisabled")
    print("database events passed: installed by migration, captured without a server, refused when broken")


if __name__ == "__main__":
    main()
