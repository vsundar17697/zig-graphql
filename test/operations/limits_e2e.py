"""One request budget for two replicas (G6.01), what becomes of a request that
cannot be counted, and what a restart, a rolling change and a clock that went
back do to the count.

    zig build && python3 test/operations/limits_e2e.py
"""
import contextlib
import json
import os
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test", "test/replay"):
    sys.path.insert(0, str(ROOT / directory))
from bind import bind  # noqa: E402
import replay  # noqa: E402

BIN = ROOT / "zig-out/bin"
QUERY = "{ todo { id } }"


def main():
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        password, secret = secrets.token_hex(16), secrets.token_hex(32)
        db = replay.docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                           "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(replay.docker, "rm", "-f", "-v", db)
        replay.wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]
                                           ).returncode == 0, "database startup")
        db_port = replay.port(db, 5432)
        command = ["docker", "exec", "-i", db, "psql", "-qAt", "-v", "ON_ERROR_STOP=1", "-U", "pggql", "-d", "app"]

        def psql(sql):
            done = subprocess.run(command, input=sql, capture_output=True, text=True, timeout=60)
            assert done.returncode == 0, (sql, done.stderr)
            return done.stdout.strip()

        replay.wait(lambda: subprocess.run([*command[:-1], "pggql", "-c", "CREATE DATABASE app"], capture_output=True).returncode == 0,
                    "database")
        psql("CREATE TABLE todo (id int PRIMARY KEY)")
        bind("app", "127.0.0.1", db_port, "pggql", password)
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        environment = dict(clean, PG_GQL_DB_PORT=db_port, PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app",
                           PG_GQL_ADMIN_SECRET=secret, PG_GQL_LISTEN_HOST="127.0.0.1")

        def metadata(rated, **limits):
            path = directory / f"metadata-{secrets.token_hex(4)}.json"
            path.write_text(json.dumps({
                "version": 1, "tables": ["todo"],
                "roles": [{"name": name, "select": [{"collection": "todo", "columns": ["id"], "predicate": {}}]}
                          for name in ("rated", "other", "free")],
                "limits": dict({"roles": {"rated": {"requests_per_minute": rated}, "other": {"requests_per_minute": 2}}}, **limits),
                "endpoints": [{"name": "todo", "method": "GET", "path": "/api/v1/todo", "query": QUERY}]}))
            return path

        def serve(file, user="pggql", word=password, fails=False):
            port, management = replay.free_port(), replay.free_port()
            log = open(directory / f"server-{port}.log", "w+")
            scope.callback(log.close)
            process = subprocess.Popen([BIN / "pg-gql-server"], stdout=subprocess.DEVNULL, stderr=log, env=dict(
                environment, PG_GQL_METADATA_FILE=str(file), PG_GQL_LISTEN_PORT=port, PG_GQL_DB_USER=user, PG_GQL_DB_PASSWORD=word,
                PG_GQL_MANAGEMENT_PORT=management))
            scope.callback(process.wait, timeout=30)
            scope.callback(process.kill)
            if fails:
                assert process.wait(timeout=30) != 0
                log.seek(0)
                return log.read()
            replay.wait(lambda: process.poll() is None and replay.http_ok(f"http://127.0.0.1:{management}/readyz"), "server")
            base = f"http://127.0.0.1:{port}"

            def ask(role="rated", path="/v1/graphql"):
                headers = {"x-hasura-admin-secret": secret, "content-type": "application/json"}
                if role:
                    headers["x-hasura-role"] = role
                body = json.dumps({"query": QUERY}).encode() if path == "/v1/graphql" else None
                try:
                    with urllib.request.urlopen(urllib.request.Request(base + path, data=body, headers=headers), timeout=20) as answer:
                        return answer.status, answer.read().decode()
                except urllib.error.HTTPError as refused:
                    return refused.code, refused.read().decode()

            def stop():
                process.kill()
                process.wait()

            def metric(name):
                request = urllib.request.Request(f"http://127.0.0.1:{management}/metrics", headers={"x-hasura-admin-secret": secret})
                with urllib.request.urlopen(request, timeout=20) as answer:
                    return int([line for line in answer.read().decode().splitlines() if line.startswith(name + " ")][0].split()[1])

            return ask, stop, metric

        def fresh_minute(spare=20):
            # The database's minute, which is the one that counts.
            left = float(psql("SELECT 60 - mod(extract(epoch FROM clock_timestamp())::numeric, 60)"))
            if left < spare:
                time.sleep(left + 0.2)

        def statuses(asks, count, **how):
            with ThreadPoolExecutor(16) as pool:
                return sorted(pool.map(lambda i: asks[i % len(asks)](**how)[0], range(count)))

        # One budget, however the requests are spread, and one for each role.
        first, stop_first, _ = serve(metadata(20))
        second, stop_second, _ = serve(metadata(20))
        fresh_minute()
        assert statuses([first, second], 60) == [200] * 20 + [429] * 40
        assert "rate-limit-exceeded" in first()[1] and second()[0] == 429
        assert statuses([first, second], 4, role="other") == [200, 200, 429, 429]
        assert statuses([first, second], 6, role="free") == [200] * 6
        assert statuses([first, second], 6, role=None) == [200] * 6
        assert first("rated", "/api/v1/todo")[0] == 429 and second("free", "/api/v1/todo")[0] == 200
        assert psql("SELECT used FROM pggql_control.rate WHERE role = 'rated'") == "20"

        # A restart forgets nothing, and a replica with a newer limit shares
        # the count with one that has the older.
        stop_second()
        second, stop_second, _ = serve(metadata(23))
        assert statuses([second], 5) == [200] * 3 + [429] * 2
        assert first()[0] == 429

        # A database clock that went back starts a new minute; one a minute
        # behind a row only counts into it.
        psql("UPDATE pggql_control.rate SET minute = minute + 1, used = 1000 WHERE role = 'other'")
        third, stop_third, _ = serve(metadata(23))
        assert third("other")[0] == 429
        psql("UPDATE pggql_control.rate SET minute = minute + 60 WHERE role = 'other'")
        fourth, stop_fourth, _ = serve(metadata(23))
        assert statuses([fourth], 3, role="other") == [200, 200, 429]
        for stop in (stop_first, stop_second, stop_third, stop_fourth):
            stop()

        # A budget that cannot be counted: refused by default, admitted where
        # the metadata says so. Either way it is counted as an outage, and a
        # role with no limit is not held up.
        for outage, status in (("refuse", 503), ("admit", 200)):
            ask, stop, metric = serve(metadata(5, outage=outage))
            fresh_minute()
            psql("DELETE FROM pggql_control.rate")
            holder = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
            holder.stdin.write("BEGIN; LOCK TABLE pggql_control.rate IN ACCESS EXCLUSIVE MODE; SELECT 'held';\n")
            holder.stdin.flush()
            assert holder.stdout.readline().strip() == "held"
            began = time.monotonic()
            answer = ask()
            assert answer[0] == status and time.monotonic() - began < 8, (outage, answer)
            if status == 503:
                assert "rate-limit-unavailable" in answer[1], answer
                assert ask("rated", "/api/v1/todo")[0] == 503
            assert ask("free")[0] == 200
            assert metric("pg_gql_rate_limit_outages_total") == (2 if status == 503 else 1)
            holder.stdin.close()
            holder.wait(timeout=30)
            after = ask()
            assert after[0] == 200, (outage, after)
            stop()

        # The server's role must be able to count.
        psql("CREATE ROLE plain LOGIN PASSWORD 'plain'; GRANT SELECT ON todo TO plain")
        assert "RateStoreUnavailable" in serve(metadata(5), "plain", "plain", fails=True)
        psql("GRANT SELECT, INSERT, UPDATE ON pggql_control.rate TO plain")
        ask, stop, _ = serve(metadata(5), "plain", "plain")
        psql("DELETE FROM pggql_control.rate")
        assert ask()[0] == 200
        stop()
    print("shared limits passed: two replicas, one budget, restarts, clocks, outages and grants")


if __name__ == "__main__":
    main()
