"""Database statements per request do not grow with the number of rows (G3.04).

    zig build && python3 test/query/query_calls.py
"""
import contextlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import uuid

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
from replay import POSTGRES, docker, free_port, http_ok, port, post, wait  # noqa: E402
sys.path.insert(0, str(ROOT / "test"))
from bind import bind  # noqa: E402

SEED = """
CREATE EXTENSION pg_stat_statements;
CREATE TABLE author (id int PRIMARY KEY);
CREATE TABLE book (id int PRIMARY KEY, author_id int NOT NULL REFERENCES author);
"""
METADATA = {"version": 1, "tables": ["author", "book"], "roles": []}
# Two roots, nesting in both directions, relationship and aggregate filters.
QUERY = """query($n: Int!) {
  author(limit: $n, order_by: {id: asc}, where: {book_by_author_id_aggregate: {count: {predicate: {_gte: 0}}}}) {
    book_by_author_id(order_by: {id: asc}) { id author { book_by_author_id_aggregate { aggregate { count } } } }
    book_by_author_id_aggregate { aggregate { count } nodes { id } }
  }
  book_aggregate(limit: $n) { aggregate { count } nodes { author { id } } }
}"""


def main():
    key = secrets.token_hex(32)
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        db = docker("run", "-d", "-p", "127.0.0.1::5432", "--name", "pg-gql-calls-" + uuid.uuid4().hex,
                    "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + key, POSTGRES,
                    "-c", "shared_preload_libraries=pg_stat_statements")
        scope.callback(docker, "rm", "-f", "-v", db)
        wait(lambda: subprocess.run(
            ["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]
        ).returncode == 0, "database startup")

        def psql(sql):
            return subprocess.run(["docker", "exec", "-i", db, "psql", "-qtA", "-v", "ON_ERROR_STOP=1", "-U", "pggql"],
                                  input=sql, text=True, check=True, capture_output=True, timeout=60).stdout.strip()

        psql(SEED)
        psql("INSERT INTO author SELECT generate_series(1, 200);"
             "INSERT INTO book SELECT n, 1 + n % 200 FROM generate_series(1, 1000) n;")
        bind("pggql", "127.0.0.1", port(db, 5432), "pggql", key)
        path = Path(directory) / "metadata.json"
        path.write_text(json.dumps(METADATA))
        listen = free_port()
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        process = subprocess.Popen([str(ROOT / "zig-out/bin/pg-gql-server")], env=dict(
            clean, PG_GQL_DB_PORT=port(db, 5432), PG_GQL_DB_PASSWORD=key, PG_GQL_ADMIN_SECRET=key,
            PG_GQL_METADATA_FILE=str(path), PG_GQL_LISTEN_HOST="127.0.0.1", PG_GQL_LISTEN_PORT=listen),
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        scope.callback(process.wait, timeout=10)
        scope.callback(process.terminate)
        url = f"http://127.0.0.1:{listen}"
        wait(lambda: process.poll() is None and http_ok(url + "/readyz"), "startup")

        def calls(parents):
            body = {"query": QUERY, "variables": {"n": parents}}
            headers = {"x-hasura-admin-secret": key}
            # Once first, so the connection's own preparation is not counted.
            post(url + "/v1/graphql", body, headers)
            psql("SELECT pg_stat_statements_reset();")
            answer = post(url + "/v1/graphql", body, headers)["body"]
            assert len(answer["data"]["author"]) == parents, str(answer)[:500]
            return int(psql("SELECT coalesce(sum(calls), 0) FROM pg_stat_statements "
                            "WHERE query NOT LIKE '%pg_stat_statements%';"))

        few, many = calls(1), calls(200)
        assert few == many, (few, many)
        print(f"query calls passed: {many} statements for 1 parent and for 200")


if __name__ == "__main__":
    main()
