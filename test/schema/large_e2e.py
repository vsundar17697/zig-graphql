"""A schema of a thousand tables: the server starts, says what it serves, answers
at once and does not need much memory for it.

    zig build && python3 test/schema/large_e2e.py
"""
import contextlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
from replay import POSTGRES, bind, docker, free_port, http_ok, port, post, wait  # noqa: E402

TABLES = 1000
# Each refers to the one before and to the first, so relationships are many too.
DDL = f"""DO $$ BEGIN
CREATE TABLE t0 (id int PRIMARY KEY, name text);
FOR n IN 1..{TABLES - 1} LOOP
  EXECUTE format('CREATE TABLE t%s (id int PRIMARY KEY, first_id int REFERENCES t0, before_id int REFERENCES t%s, name text NOT NULL, amount numeric, made timestamptz,
    open boolean, detail jsonb, size bigint, tags text[])', n, n - 1);
END LOOP; END $$;
INSERT INTO t0 VALUES (1, 'first');
"""
WHOLE = "{ __schema { types { name fields { name args { name type { name ofType { name } } } type { name ofType { name } } } inputFields { name } } } }"


def main():
    password, admin = secrets.token_hex(24), secrets.token_hex(32)
    with contextlib.ExitStack() as scope:
        # A thousand tables in one transaction take more locks than it keeps by default.
        database = docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + password, POSTGRES,
                          "-c", "max_locks_per_transaction=2048")
        scope.callback(docker, "rm", "-f", "-v", database)
        wait(lambda: subprocess.run(["docker", "exec", database, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0, "PostgreSQL")
        subprocess.run(["docker", "exec", "-i", database, "psql", "-q", "-v", "ON_ERROR_STOP=1", "-h", "127.0.0.1", "-U", "pggql"],
                       input=DDL + f"INSERT INTO t{TABLES - 1} (id, first_id, name) VALUES (7, 1, 'last');", text=True, check=True, stdout=subprocess.DEVNULL)
        bind("pggql", "127.0.0.1", port(database, 5432), "pggql", password)
        listen = free_port()
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        began = time.monotonic()
        server = subprocess.Popen([str(ROOT / "zig-out/bin/pg-gql-server")], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=dict(
            clean, PG_GQL_DB_PORT=port(database, 5432), PG_GQL_DB_PASSWORD=password, PG_GQL_ADMIN_SECRET=admin, PG_GQL_LISTEN_HOST="127.0.0.1", PG_GQL_LISTEN_PORT=listen))
        scope.callback(server.wait, timeout=10)
        scope.callback(server.terminate)
        url = f"http://127.0.0.1:{listen}"
        wait(lambda: server.poll() is not None or http_ok(url + "/readyz"), "server")
        assert server.poll() is None
        started = time.monotonic() - began

        def ask(query):
            began = time.monotonic()
            body = post(url + "/v1/graphql", {"query": query}, {"x-hasura-admin-secret": admin})["body"]
            assert "errors" not in body, str(body)[:500]
            return body["data"], time.monotonic() - began
        last = f"t{TABLES - 1}"
        found, _ = ask(f"{{ {last} {{ id name first {{ name }} }} }}")
        assert found == {last: [{"id": 7, "name": "last", "first": {"name": "first"}}]}, found
        took = sorted(ask(f"{{ t{n} {{ id }} }}")[1] for n in range(0, TABLES, 20))
        schema, described = ask(WHOLE)
        names = {one["name"] for one in schema["__schema"]["types"]}
        assert all(f"t{n}" in names for n in range(TABLES)), len(names)
        memory = int((Path(f"/proc/{server.pid}/status").read_text().partition("VmHWM:")[2].split()[0])) // 1024 if sys.platform == "linux" else 0
        figures = {"start s": round(started, 1), "middle answer ms": round(took[len(took) // 2] * 1000, 1), "whole schema s": round(described, 1),
                   "whole schema MB": round(len(json.dumps(schema)) / 1e6, 1), "most memory MB": memory}
        print(figures)
        # Loose, for a debug build on a shared machine: it finds what grows with the square.
        assert started < 60 and took[len(took) // 2] < 0.25 and described < 30 and memory < 2000, figures
    print("large schema passed")


if __name__ == "__main__":
    main()
