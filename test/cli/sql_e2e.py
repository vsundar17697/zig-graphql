"""The console's SQL editor (G3.13): `pg-gql sql` writes a migration and applies
it, `pg-gql migrate` finds nothing left to do, and only its token holder, from
its one origin, can ask. Run `zig build` first.

    python3 test/cli/sql_e2e.py
"""
import contextlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
import replay  # noqa: E402

BIN = ROOT / "zig-out/bin/pg-gql"
ORIGIN = "http://localhost:5173"


def main():
    clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        password = secrets.token_hex(24)
        env = dict(clean, PGPASSWORD=password)
        db = replay.docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                           "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(replay.docker, "rm", "-f", "-v", db)
        replay.wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]
                                           ).returncode == 0, "PostgreSQL")

        def psql(sql):
            done = subprocess.run(["docker", "exec", "-i", db, "psql", "-qAt", "-v", "ON_ERROR_STOP=1", "-U", "pggql"],
                                  input=sql, capture_output=True, text=True, timeout=60)
            assert done.returncode == 0, (sql, done.stderr)
            return done.stdout.strip()

        def write(name, value):
            path = directory / name
            path.write_text(json.dumps(value))
            return path

        manifest = write("tenancy.json", {"project": "shop", "isolation": "schema", "tenants": [
            {"id": t, "target": "db", "schema": t, "epoch": 1} for t in ("north", "south")],
            "members": [{"issuer": "i", "subject": "s", "tenant": "north", "roles": ["user"]}]})
        targets = write("targets.json", {"db": {"host": "127.0.0.1", "port": int(replay.port(db, 5432)), "user": "pggql",
                                                "database": "pggql"}})
        migrations = directory / "migrations"
        migrations.mkdir()

        def cli(*args, status=0):
            done = subprocess.run([str(BIN), *map(str, args)], capture_output=True, text=True, timeout=90, env=env)
            assert done.returncode == status, (args, done.stdout, done.stderr[-1500:])
            return json.loads(done.stdout)

        cli("setup", manifest, targets)
        port = replay.free_port()
        process = subprocess.Popen([str(BIN), "sql", str(manifest), str(targets), str(migrations), "--port", port],
                                   stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, env=env)
        scope.callback(process.wait, timeout=10)
        scope.callback(process.kill)
        started = json.loads(process.stdout.readline())
        assert started["origin"] == ORIGIN and len(started["token"]) == 64, started

        def call(body=None, token=started["token"], method=None, path="/migrations", **headers):
            head = {"origin": ORIGIN, "content-type": "application/json", **headers}
            if token:
                head["authorization"] = "Bearer " + token
            request = urllib.request.Request(started["url"] + path, None if body is None else json.dumps(body).encode(),
                                             head, method=method)
            try:
                with urllib.request.urlopen(request, timeout=30) as answer:
                    raw = answer.read()
                    return answer.status, json.loads(raw) if raw else None, dict(answer.headers)
            except urllib.error.HTTPError as error:
                return error.code, json.load(error), dict(error.headers)

        def apply(name, sql, **more):
            return call(dict({"name": name, "sql": sql}, **more))[:2]

        def files():
            return sorted(path.name for path in migrations.iterdir())

        # A browser opens connections it never uses; the next is still answered.
        import socket
        idle = socket.create_connection(("127.0.0.1", int(port)))
        scope.callback(idle.close)

        # Who may ask.
        table = "CREATE TABLE item (id int PRIMARY KEY);"
        for token in (None, secrets.token_hex(32), started["token"][:-1]):
            assert call({"name": "item", "sql": table}, token=token)[0] == 401
        assert call({"name": "item", "sql": table}, origin="http://evil.test")[0] == 403
        assert call({"name": "item", "sql": table}, host="evil.test:" + port)[0] == 403
        assert call({"name": "item", "sql": table}, **{"content-type": "text/plain"})[0] == 405
        status, _, headers = call(method="OPTIONS", token=None, **{"access-control-request-private-network": "true"})
        assert status == 204 and headers["access-control-allow-origin"] == ORIGIN, (status, headers)
        assert headers["access-control-allow-private-network"] == "true", headers
        assert files() == []

        # A script becomes the next migration, in every tenant.
        status, result = apply("item", table, down="DROP TABLE item;")
        assert status == 200 and result["name"] == "0001_item.sql", result
        assert [t["applied"] for t in result["targets"]] == [["0001_item.sql"]] * 2, result
        assert files() == ["0001_item.down.sql", "0001_item.sql"]
        assert psql("SELECT count(*) FROM information_schema.tables WHERE table_name = 'item'") == "2"
        # The CLI agrees: the same files, the same checksums.
        report = cli("migrations", manifest, targets, migrations)
        assert report["current"] and report == dict(report, targets=call()[1]["targets"]), report

        # What PostgreSQL refuses leaves nothing, and says why.
        status, result = apply("typo", "CREATE TABEL nothing ();")
        assert status == 422 and not result["kept"] and "syntax error" in result["message"], result
        status, result = apply("half", "CREATE TABLE half (id int); SELECT 1/0;")
        assert status == 422 and "division by zero" in result["message"], result
        status, result = apply("self", "CREATE TABLE committed (id int); COMMIT;")
        assert status == 422 and result["kept"] and result["error"] == "NontransactionalMigration", result
        assert files() == ["0001_item.down.sql", "0001_item.sql", "0002_self.sql"], files()
        (migrations / "0002_self.sql").unlink()
        for name in ("Bad", "../up", "", "x" * 61):
            assert apply(name, table) == (400, {"error": "InvalidMigrationName"}), name
        assert apply("empty", " \n")[0] == 400

        # Nothing older comes along with a script.
        (migrations / "0002_waiting.sql").write_text("CREATE TABLE waiting (id int);")
        assert apply("next", "SELECT 1;") == (409, {"error": "MigrationsPending"})
        cli("migrate", manifest, targets, migrations)

        # One tenant takes it and another cannot: the file stays, and resumes.
        psql("INSERT INTO south.item VALUES (-1)")
        status, result = apply("positive", "ALTER TABLE item ADD CONSTRAINT positive CHECK (id > 0);")
        assert status == 422 and result["kept"] and "positive" in result["message"], result
        assert [t["applied"] for t in result["targets"]] == [["0003_positive.sql"], []], result
        assert "0003_positive.sql" in files()
        psql("DELETE FROM south.item WHERE id = -1")
        assert [t["applied"] for t in cli("migrate", manifest, targets, migrations)["targets"]] == [[], ["0003_positive.sql"]]
    print("sql runner passed: access, apply, same digest as the CLI, refusals and a partial rollout")


if __name__ == "__main__":
    main()
