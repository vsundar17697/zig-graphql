"""When `/readyz` says a server may be sent requests. One whose connections are
all busy is under load, and stays; one whose database has stopped answering
goes, and comes back with it.

    zig build && python3 test/operations/ready_e2e.py
"""
import contextlib
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "test"), str(ROOT / "test/replay")]
from bind import bind  # noqa: E402
import replay  # noqa: E402


def main():
    password, secret = secrets.token_hex(16), secrets.token_hex(32)
    with contextlib.ExitStack() as scope:
        db = replay.docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(replay.docker, "rm", "-f", "-v", db)
        replay.wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "postgres"]).returncode == 0, "PostgreSQL")
        replay.docker("exec", db, "psql", "-q", "-h", "127.0.0.1", "-U", "postgres", "-c",
                      "CREATE VIEW slow AS SELECT 1 AS id, pg_sleep(0.3)::text AS waited")
        db_port = replay.port(db, 5432)
        bind("postgres", "127.0.0.1", db_port, "postgres", password)
        port, management = replay.free_port(), replay.free_port()
        log = scope.enter_context(tempfile.TemporaryFile("w+"))
        process = subprocess.Popen([ROOT / "zig-out/bin/pg-gql-server"], stdout=log, stderr=log, env=dict(
            {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))},
            PG_GQL_DB_PORT=db_port, PG_GQL_DB_USER="postgres", PG_GQL_DB_NAME="postgres", PG_GQL_DB_PASSWORD=password,
            PG_GQL_ADMIN_SECRET=secret, PG_GQL_LISTEN_HOST="127.0.0.1", PG_GQL_LISTEN_PORT=port, PG_GQL_MANAGEMENT_PORT=management,
            PG_GQL_TRACKED_TABLES="slow", PG_GQL_POOL_SIZE="2"))
        scope.callback(process.wait, timeout=30)
        scope.callback(process.kill)
        ready = lambda: replay.http_ok(f"http://127.0.0.1:{management}/readyz")  # noqa: E731
        try:
            replay.wait(ready, "server")
        except RuntimeError:
            log.seek(0)
            raise AssertionError(log.read()[-2000:])

        ask = lambda: replay.post(f"http://127.0.0.1:{port}/v1/graphql", {"query": "{ slow { id waited } }"}, {"x-hasura-admin-secret": secret})  # noqa: E731
        began = time.monotonic()
        assert ask()["body"]["data"]["slow"][0]["id"] == 1 and time.monotonic() - began >= 0.3

        stop, answered = threading.Event(), []

        def load():
            while not stop.is_set():
                with contextlib.suppress(OSError):
                    answered.append("data" in ask()["body"])

        askers = [threading.Thread(target=load) for _ in range(6)]
        [asker.start() for asker in askers]
        scope.callback(stop.set)
        time.sleep(1)
        # Six callers and two connections: there is hardly ever one to spare.
        probes = [(time.sleep(0.02), ready())[1] for _ in range(150)]
        assert all(probes), f"{probes.count(False)} of {len(probes)} probes called a busy server not ready"
        assert len(answered) > 10 and all(answered), len(answered)

        # A database that answers nobody, though every connection to it stands.
        replay.docker("pause", db)
        paused = time.monotonic()
        replay.wait(lambda: not ready(), "not ready")
        assert time.monotonic() - paused < 15
        time.sleep(2)
        assert not any((time.sleep(0.1), ready())[1] for _ in range(10))
        replay.docker("unpause", db)
        replay.wait(ready, "ready again")
        stop.set()
        [asker.join() for asker in askers]
    print("readiness passed: busy is ready, a hung database is not")


if __name__ == "__main__":
    main()
