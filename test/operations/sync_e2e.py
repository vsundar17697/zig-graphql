"""Metadata synchronization (G6.07): what one replica activates every replica
serves, a stale one cannot publish over it, and one that cannot serve it leaves
service instead of answering with what was taken back.

    zig build && python3 test/operations/sync_e2e.py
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
for directory in ("test", "test/replay"):
    sys.path.insert(0, str(ROOT / directory))
from bind import bind  # noqa: E402
import replay  # noqa: E402

BIN = ROOT / "zig-out/bin"


def role(*columns):
    return {"name": "user", "select": [{"collection": "todo", "columns": list(columns)}]}


def main():
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        password, secret = secrets.token_hex(16), secrets.token_hex(32)
        db = replay.docker("run", "-d", "-p", f"127.0.0.1:{replay.free_port()}:5432", "-e", "POSTGRES_USER=pggql",
                           "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(replay.docker, "rm", "-f", "-v", db)
        replay.wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]
                                           ).returncode == 0, "database startup")
        db_port = replay.port(db, 5432)
        command = ["docker", "exec", "-i", db, "psql", "-qAt", "-v", "ON_ERROR_STOP=1", "-U", "pggql", "-d"]

        def psql(sql):
            done = subprocess.run([*command, "app"], input=sql, capture_output=True, text=True, timeout=60)
            assert done.returncode == 0, (sql, done.stderr)
            return done.stdout.strip()

        replay.wait(lambda: subprocess.run([*command, "pggql", "-c", "CREATE DATABASE app"], capture_output=True).returncode == 0,
                    "database")
        psql("CREATE TABLE todo (id int PRIMARY KEY, title text NOT NULL); INSERT INTO todo VALUES (1, 'one')")
        bind("app", "127.0.0.1", db_port, "pggql", password)
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        environment = dict(clean, PG_GQL_DB_PORT=db_port, PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app",
                           PG_GQL_ADMIN_SECRET=secret, PG_GQL_LISTEN_HOST="127.0.0.1")
        declared = {"version": 1, "tables": ["todo"], "roles": [role("id", "title")]}

        def serve(name, fails=False, sync="1", **more):
            metadata = directory / f"{name}.json"
            if not metadata.exists():
                metadata.write_text(json.dumps(declared))
            public, management = replay.free_port(), replay.free_port()
            log = open(directory / f"{name}-{public}.log", "w+")
            scope.callback(log.close)
            process = subprocess.Popen([BIN / "pg-gql-server"], stdout=subprocess.DEVNULL, stderr=log, env=dict(
                environment, PG_GQL_METADATA_FILE=str(metadata), PG_GQL_LISTEN_PORT=public,
                PG_GQL_MANAGEMENT_PORT=management, PG_GQL_SYNC_SECONDS=sync, **more))
            scope.callback(process.wait, timeout=30)
            scope.callback(process.kill)
            if fails:
                assert process.wait(timeout=30) != 0
                log.seek(0)
                return log.read()
            replay.wait(lambda: process.poll() is None and replay.http_ok(f"http://127.0.0.1:{management}/healthz"), name)
            return {"public": public, "management": management, "file": metadata}

        def call(port, path, body=None, headers=None):
            headers = {"content-type": "application/json", **(headers or {"x-hasura-admin-secret": secret})}
            request = urllib.request.Request(f"http://127.0.0.1:{port}{path}",
                                             data=None if body is None else json.dumps(body).encode(), headers=headers)
            try:
                with urllib.request.urlopen(request, timeout=20) as answer:
                    return answer.status, json.loads(answer.read())
            except urllib.error.HTTPError as refused:
                return refused.code, json.loads(refused.read())

        def revision(replica):
            return call(replica["management"], "/revision")[1]["revision"]

        def publish(replica, metadata, expected=None):
            return call(replica["management"], "/revision", {"expected": expected or revision(replica),
                                                             "metadata": metadata, "allow_breaking": True})

        def read(replica, query="{ todo { id title } }"):
            return call(replica["public"], "/v1/graphql", {"query": query},
                        {"x-hasura-admin-secret": secret, "x-hasura-role": "user"})[1]

        assert "InvalidRevisionSync" in serve("bad", fails=True, sync="600")
        one = serve("one", PG_GQL_CURSOR_KEYS=secrets.token_hex(32))
        two = serve("two")
        assert revision(one) == revision(two) and "data" in read(two)

        # Access taken back on one replica is gone from the other, unasked.
        narrowed = dict(declared, roles=[role("id")])
        status, applied = publish(one, narrowed)
        assert status == 200, applied
        replay.wait(lambda: revision(two) == applied["revision"], "the other replica")
        assert read(two).get("errors") and read(two, "{ todo { id } }")["data"]["todo"], read(two)
        assert json.loads(two["file"].read_text()) == narrowed

        # One that has not caught up cannot publish over what it has not seen.
        slow = serve("slow", sync="60")
        before = revision(slow)
        status, applied = publish(one, declared)
        assert status == 200, applied
        status, refused = publish(slow, narrowed, before)
        assert status == 409 and refused["error"] == "RevisionConflict", refused
        assert psql("SELECT sequence FROM pggql_control.published") == "2"

        # A replica started with an old file serves what is published.
        old = directory / "late.json"
        old.write_text(json.dumps(narrowed))
        late = serve("late")
        assert revision(late) == applied["revision"] and json.loads(old.read_text()) == declared

        # One that cannot serve it keeps the old one and leaves service.
        # The old one is whichever it had: let it have the last.
        replay.wait(lambda: revision(two) == applied["revision"], "the last one it can serve")
        status, applied = publish(one, dict(declared, pages=["todo"]))
        assert status == 200, applied
        replay.wait(lambda: call(two["management"], "/readyz")[0] == 503, "not ready")
        assert call(two["management"], "/readyz")[1] == {"status": "revision behind"}
        assert revision(two) != applied["revision"] and "data" in read(two)
        assert call(one["management"], "/readyz")[0] == 200
        assert "CursorKeyRequired" in serve("new", fails=True)
        status, applied = publish(one, declared)
        assert status == 200, applied
        replay.wait(lambda: call(two["management"], "/readyz")[0] == 200 and revision(two) == applied["revision"],
                    "back in service")

        # The database away for a while, the next look finds what was missed.
        replay.docker("restart", "-t", "1", db)
        replay.wait(lambda: subprocess.run([*command, "app", "-c", "SELECT 1"], capture_output=True).returncode == 0,
                    "database back")
        replay.wait(lambda: publish(one, narrowed)[0] == 200, "publishing again")
        replay.wait(lambda: revision(two) == revision(one), "caught up")
        assert read(two).get("errors")
    print("revision sync passed: revocation on every replica, stale writers, restarts, a replica left behind and an outage")


if __name__ == "__main__":
    main()
