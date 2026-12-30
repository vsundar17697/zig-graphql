"""Deployment (G6.07): the signed archive is what was built, runs from where it
is unpacked, finishes the requests it holds when told to stop, serves the same
from a restored database, and refuses one a later release has changed.

    python3 test/operations/release_e2e.py

PG_GQL_PREVIOUS_BIN names an earlier release's bin directory, to also go back to
it over the same database and forward again.
"""
import contextlib
import json
import os
from pathlib import Path
import re
import secrets
import signal
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test", "test/replay"):
    sys.path.insert(0, str(ROOT / directory))
import replay  # noqa: E402


def main():
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)

        def shell(*args, fails=False, **how):
            done = subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=1200, **how)
            assert (done.returncode != 0) == fails, (args, done.stdout[-800:], done.stderr[-1500:])
            return done.stdout

        # The archive, its signature, and what tampering with either does.
        def signer(name):
            shell("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", directory / name)
            allowed = directory / f"{name}.allowed"
            allowed.write_text("release " + (directory / f"{name}.pub").read_text())
            return allowed

        trusted, stranger = signer("release"), signer("stranger")
        out = directory / "dist"
        archive = Path(shell(ROOT / "scripts/package.sh", out, directory / "release").strip().splitlines()[-1])
        verify = ROOT / "scripts/verify-release.sh"
        shell(verify, out, trusted)
        shell(verify, out, stranger, fails=True)
        whole, sums = archive.read_bytes(), (out / "SHA256SUMS").read_text()
        archive.write_bytes(whole[:-1] + bytes([whole[-1] ^ 1]))
        shell(verify, out, trusted, fails=True)
        (out / "SHA256SUMS").write_text(sums.replace(sums[:8], "0" * 8))
        shell(verify, out, trusted, fails=True)
        archive.write_bytes(whole)
        (out / "SHA256SUMS").write_text(sums)
        shell(verify, out, trusted)
        with tarfile.open(archive) as unpacked:
            unpacked.extractall(directory / "installed")
        installed = next((directory / "installed").iterdir())
        BIN = installed / "bin"
        version = json.loads(shell(BIN / "pg-gql", "version"))["version"]
        assert version in archive.name and (installed / "docs/guides/README.md").exists()
        assert (installed / "share/console/index.html").exists()
        # The list of its parts and the licences name the same.
        notices, listed = ((installed / name).read_text() for name in ("THIRD_PARTY_NOTICES.md", "share/console/licenses.txt"))
        parts = json.loads((installed / "sbom.cdx.json").read_text())
        parts = [parts["metadata"]["component"], *parts["components"]] + [inner for part in parts["components"] for inner in part.get("components", ())]
        packages = set(re.findall(r"^## (\S+) - (\S+) \(", listed, re.M))
        assert len(packages) > 20 and packages <= {(part["name"], part.get("version")) for part in parts}, (packages, parts)
        assert len(parts) == 1 + len(packages) + len(re.findall(r"^\|.*\| \[.+?\]\(http", notices, re.M)), (parts, packages)
        assert parts[0]["version"] == version and (installed / "LICENSE").exists() and all(part["licenses"] for part in parts), parts
        # The archive says what it is, and which standard it holds projects to.
        built = json.loads((installed / "release.json").read_text())
        said = json.loads(shell(BIN / "pg-gql", "version"))
        assert {k: built[k] for k in said} == said and built["standard"] == 1, (built, said)
        assert built["cpu"] == "baseline" and built["postgres_tested"] == [16, 17, 18, 19] and built["zig"] and any("libpq" in x for x in built["libraries"]), built
        assert f"# Standard revision {built['standard']}" in (installed / "docs/standard.md").read_text()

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
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        environment = dict(clean, PG_GQL_DB_PORT=db_port, PG_GQL_DB_PASSWORD=password,
                           PG_GQL_ADMIN_SECRET=secret, PG_GQL_LISTEN_HOST="127.0.0.1", PG_GQL_SYNC_SECONDS="1")

        def targets(database):
            path = directory / f"{database}.targets.json"
            path.write_text(json.dumps({"main": {"host": "127.0.0.1", "port": int(db_port), "user": "pggql",
                                                 "database": database}}))
            return path

        project = directory / "project.json"
        project.write_text(json.dumps({"project": "release", "isolation": "database",
                                       "tenants": [{"id": "main", "target": "main", "epoch": 1}]}))
        migrations = directory / "migrations"
        migrations.mkdir()
        (migrations / "0001_todo.sql").write_text(
            "CREATE TABLE todo (id int PRIMARY KEY, title text NOT NULL); INSERT INTO todo VALUES (1, 'one');")
        operator = dict(environment, PGPASSWORD=password)
        shell(BIN / "pg-gql", "setup", project, targets("app"), env=operator)
        shell(BIN / "pg-gql", "migrate", project, targets("app"), migrations, env=operator)
        declared = {"version": 1, "tables": ["todo"]}

        def serve(name, database="app", bin=BIN, fails=False, sync=True):
            metadata = directory / f"{name}.json"
            metadata.write_text(json.dumps(declared))
            public, management = replay.free_port(), replay.free_port()
            log = open(directory / f"{name}.log", "w+")
            scope.callback(log.close)
            settings = dict(environment, PG_GQL_DB_NAME=database, PG_GQL_METADATA_FILE=str(metadata),
                            PG_GQL_LISTEN_PORT=public, PG_GQL_MANAGEMENT_PORT=management)
            if not sync:
                del settings["PG_GQL_SYNC_SECONDS"]
            process = subprocess.Popen([bin / "pg-gql-server"], stdout=subprocess.DEVNULL, stderr=log, env=settings)
            scope.callback(process.wait, timeout=30)
            scope.callback(process.kill)
            if fails:
                assert process.wait(timeout=30) != 0
                log.seek(0)
                return log.read()
            replay.wait(lambda: process.poll() is None and replay.http_ok(f"http://127.0.0.1:{management}/healthz"), name)
            return {"public": public, "management": management, "process": process}

        def call(port, path, body=None):
            request = urllib.request.Request(f"http://127.0.0.1:{port}{path}",
                                             data=None if body is None else json.dumps(body).encode(),
                                             headers={"content-type": "application/json", "x-hasura-admin-secret": secret})
            try:
                with urllib.request.urlopen(request, timeout=30) as answer:
                    return answer.status, json.loads(answer.read())
            except urllib.error.HTTPError as refused:
                return refused.code, json.loads(refused.read())

        def titles(server):
            status, answer = call(server["public"], "/v1/graphql", {"query": "{ todo(order_by: {id: asc}) { title } }"})
            assert status == 200 and "errors" not in answer, answer
            return [row["title"] for row in answer["data"]["todo"]]

        def add(server, id, title):
            answer = call(server["public"], "/v1/graphql", {"query":
                          f'mutation {{ insert_todo_one(object: {{id: {id}, title: "{title}"}}) {{ id }} }}'})[1]
            assert "errors" not in answer, answer

        current = serve("current")
        status = call(current["management"], "/revision")[1]
        assert status["release"] == version, status
        applied = call(current["management"], "/revision", {"expected": status["revision"], "metadata": declared})
        assert applied[0] == 200, applied
        add(current, 2, "two")

        # Told to stop while a request waits, it answers it and then leaves.
        holder = subprocess.Popen([*command, "app"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        holder.stdin.write("BEGIN; LOCK TABLE todo IN ACCESS EXCLUSIVE MODE; SELECT 'held';\n")
        holder.stdin.flush()
        assert holder.stdout.readline().strip() == "held"
        answered = []
        waiting = threading.Thread(target=lambda: answered.append(titles(current)))
        waiting.start()
        replay.wait(lambda: psql("SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock'") == "1", "waiting")
        current["process"].send_signal(signal.SIGTERM)
        time.sleep(0.5)
        assert current["process"].poll() is None
        holder.stdin.close()
        holder.wait(timeout=30)
        waiting.join(timeout=30)
        assert answered == [["one", "two"]] and current["process"].wait(timeout=30) == 0, answered

        # A dump restored elsewhere serves the same data, revision and history.
        shell("docker", "exec", db, "pg_dump", "-U", "pggql", "-Fc", "-f", "/tmp/app.dump", "app")
        psql("CREATE DATABASE restored", "pggql")
        shell("docker", "exec", db, "pg_restore", "-U", "pggql", "--exit-on-error", "-d", "restored", "/tmp/app.dump")
        restored = serve("restored", "restored")
        assert titles(restored) == ["one", "two"]
        assert call(restored["management"], "/revision")[1]["revision"] == applied[1]["revision"]
        again = shell(BIN / "pg-gql", "migrate", project, targets("restored"), migrations, env=operator)
        assert json.loads(again)["targets"][0]["applied"] == [], again

        # Back to the previous release over the same database, and forward.
        previous = os.environ.get("PG_GQL_PREVIOUS_BIN")
        if previous:
            older = serve("previous", bin=Path(previous), sync=False)
            assert titles(older) == ["one", "two"]
            add(older, 3, "three")
            # An earlier release need not drain.
            older["process"].send_signal(signal.SIGTERM)
            older["process"].wait(timeout=30)
            forward = serve("forward")
            assert titles(forward) == ["one", "two", "three"]

        # What a later release recorded in another form, this one will not guess at.
        psql("ALTER TABLE pggql_control.project DISABLE TRIGGER immutable; UPDATE pggql_control.project SET format = 2")
        assert "UnsupportedRecord" in serve("downgraded", fails=True)
    print(f"release {version} passed: signature, install, drain, restore{', previous release' if previous else ''} and downgrade guard")


if __name__ == "__main__":
    main()
