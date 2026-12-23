"""The server behind PgBouncer in transaction mode: sixteen connections share
three, and every answer is still its own caller's.

    zig build && python3 test/operations/pooler_e2e.py   # needs pgbouncer
"""
from concurrent.futures import ThreadPoolExecutor
import contextlib
import http.client
import json
import os
from pathlib import Path
import random
import re
import secrets
import socket
import subprocess
import sys
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
from replay import POSTGRES, docker, free_port, http_ok, port, wait  # noqa: E402
sys.path.insert(0, str(ROOT / "test"))
from bind import bind  # noqa: E402

TABLES = [f"t{number}" for number in range(12)]
CONNECTIONS = 16


def drop_setting(listener, database):
    """Passes one connection on with standard_conforming_strings off."""
    client, _ = listener.accept()
    server = socket.create_connection(("127.0.0.1", database))

    def pass_on(source, target):
        with contextlib.suppress(OSError):
            while data := source.recv(65536):
                target.sendall(data.replace(b"standard_conforming_strings=on", b"standard_conforming_strings=0 "))
            target.shutdown(socket.SHUT_WR)

    back = threading.Thread(target=pass_on, args=(server, client), daemon=True)
    back.start()
    with client, server:
        pass_on(client, server)
        back.join()


def main():
    password, secret = secrets.token_hex(32), secrets.token_hex(32)
    clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        directory = Path(directory)
        db = docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                    "-e", "POSTGRES_PASSWORD=" + password, POSTGRES)
        scope.callback(docker, "rm", "-f", "-v", db)
        wait(lambda: subprocess.run(
            ["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0, "database")
        subprocess.run(
            ["docker", "exec", "-i", db, "psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-U", "pggql"],
            input="".join(f"CREATE TABLE {name} (id int PRIMARY KEY, v text);"
                          f"INSERT INTO {name} SELECT n, '{name}-' || n FROM generate_series(1, 50) n;" for name in TABLES),
            text=True, check=True, timeout=60)
        bind("pggql", "127.0.0.1", port(db, 5432), "pggql", password)

        # PgBouncer will not run as root.
        directory.chmod(0o755)
        users = directory / "users.txt"
        users.write_text(f'"pggql" "{password}"\n')
        as_other = ["runuser", "-u", "postgres", "--"] if os.geteuid() == 0 else []

        @contextlib.contextmanager
        def serve(name, *settings, starts=True):
            pooled, listen = free_port(), free_port()
            ini = directory / f"{name}.ini"
            ini.write_text("\n".join([
                "[databases]", f"pggql = host=127.0.0.1 port={port(db, 5432)}", "[pgbouncer]",
                "listen_addr = 127.0.0.1", f"listen_port = {pooled}", "unix_socket_dir =",
                "auth_type = scram-sha-256", f"auth_file = {users}", "pool_mode = transaction",
                "default_pool_size = 3", *settings]) + "\n")
            log = directory / f"{name}.log"
            with contextlib.ExitStack() as inner, log.open("w") as sink:
                pooler = subprocess.Popen([*as_other, "pgbouncer", str(ini)],
                                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                inner.callback(pooler.wait, timeout=10)
                inner.callback(pooler.terminate)
                wait(lambda: subprocess.run(["pg_isready", "-q", "-h", "127.0.0.1", "-p", pooled]).returncode == 0
                     if starts else pooler.poll() is None, "pooler")
                process = subprocess.Popen(
                    [str(ROOT / "zig-out/bin/pg-gql-server")], stdout=subprocess.DEVNULL, stderr=sink,
                    env=dict(clean, PG_GQL_DB_HOST="127.0.0.1", PG_GQL_DB_PORT=pooled, PG_GQL_DB_PASSWORD=password,
                             PG_GQL_ADMIN_SECRET=secret, PG_GQL_TRACKED_TABLES=",".join(TABLES),
                             PG_GQL_LISTEN_PORT=listen, PG_GQL_POOL_SIZE=str(CONNECTIONS)))
                inner.callback(process.wait, timeout=20)
                inner.callback(process.terminate)
                if starts:
                    wait(lambda: process.poll() is None and http_ok(f"http://127.0.0.1:{listen}/readyz"), "server")
                yield listen, process, log

        def ask(listen, query, variables):
            with contextlib.closing(http.client.HTTPConnection("127.0.0.1", int(listen), timeout=20)) as connection:
                connection.request("POST", "/v1/graphql", json.dumps({"query": query, "variables": variables}),
                                   {"Content-Type": "application/json", "x-hasura-admin-secret": secret})
                return json.loads(connection.getresponse().read())

        def right(listen, number):
            chosen = random.Random(number)
            table, row = chosen.choice(TABLES), chosen.randrange(1, 51)
            expected = {"id": row, "v": f"{table}-{row}"}
            if number % 10 == 0:
                field = f"update_{table}_by_pk"
                query = f"mutation($id: Int!, $v: String!) {{ {field}(pk_columns: {{id: $id}}, _set: {{v: $v}}) {{ id v }} }}"
            else:
                field, query = f"{table}_by_pk", f"query($id: Int!) {{ {table}_by_pk(id: $id) {{ id v }} }}"
            variables = {"id": row, "v": expected["v"]} if number % 10 == 0 else {"id": row}
            answer = ask(listen, query, variables)
            assert answer == {"data": {field: expected}}, (number, answer)

        ignored = "ignore_startup_parameters = statement_timeout"
        for name, kept in (("without", 0), ("with", 200)):
            with serve(name, ignored, f"max_prepared_statements = {kept}") as (listen, _, log), \
                    ThreadPoolExecutor(CONNECTIONS) as clients:
                list(clients.map(lambda number: right(listen, number), range(3000)))
                failed = re.findall(r"sqlstate=(\w+)", log.read_text())
                # Prepared statements that are not the session's own are given
                # up for good, and never reach a caller.
                assert len(failed) <= (CONNECTIONS * 2 if kept == 0 else 0), (name, failed)

        # A pooler that refuses the connection is named as the reason.
        with serve("refuses", "max_prepared_statements = 200", starts=False) as (_, process, log):
            assert process.wait(timeout=30) != 0
            assert "pooler-refuses-a-setting" in log.read_text(), log.read_text()

        # One that drops the setting the generated SQL is only safe with, as old
        # ones do, is refused.
        listener = scope.enter_context(socket.create_server(("127.0.0.1", 0)))
        threading.Thread(target=drop_setting, args=(listener, int(port(db, 5432))), daemon=True).start()
        done = subprocess.run(
            [str(ROOT / "zig-out/bin/pg-gql-server")], capture_output=True, text=True, timeout=30,
            env=dict(clean, PG_GQL_DB_HOST="127.0.0.1", PG_GQL_DB_PORT=str(listener.getsockname()[1]),
                     PG_GQL_DB_PASSWORD=password, PG_GQL_ADMIN_SECRET=secret, PG_GQL_TRACKED_TABLES=",".join(TABLES),
                     PG_GQL_LISTEN_PORT=free_port()))
        assert done.returncode != 0 and "standard-conforming-strings-off" in done.stderr, done.stderr
    print("pooler e2e passed")


if __name__ == "__main__":
    main()
