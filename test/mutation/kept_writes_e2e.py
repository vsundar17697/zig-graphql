"""Writes that repeat are kept prepared by PostgreSQL. Whatever happens to the table or
the statement meanwhile, each write must be made once, or not at all and say so.

    zig build && python3 test/mutation/kept_writes_e2e.py
"""
import contextlib
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
for place in ("test", "test/replay"):
    sys.path.insert(0, str(ROOT / place))
from bind import bind  # noqa: E402
from replay import POSTGRES, docker, free_port, http_ok, port, post, wait  # noqa: E402

DDL = """
CREATE TABLE item (id int PRIMARY KEY, name text NOT NULL, size int NOT NULL DEFAULT 0 CHECK (size < 1000000000));
CREATE TABLE made (id bigint GENERATED ALWAYS AS IDENTITY, item_id int, kept int);
CREATE FUNCTION note_made() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO made (item_id, kept) SELECT NEW.id, count(*) FROM pg_prepared_statements WHERE statement LIKE 'WITH mutated%'; RETURN NEW; END $$;
CREATE TRIGGER noted AFTER INSERT ON item FOR EACH ROW EXECUTE FUNCTION note_made();
"""


def main():
    password, secret = secrets.token_hex(24), secrets.token_hex(24)
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        db = docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + password, POSTGRES)
        scope.callback(docker, "rm", "-f", "-v", db)
        wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0, "database")

        def psql(sql):
            return subprocess.run(["docker", "exec", "-i", db, "psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-U", "pggql"],
                                  input=sql, text=True, check=True, capture_output=True, timeout=60).stdout.strip()

        psql(DDL)
        bind("pggql", "127.0.0.1", port(db, 5432), "pggql", password)
        listen, log = free_port(), Path(directory) / "log"
        with log.open("w") as sink:
            server = subprocess.Popen([str(ROOT / "zig-out/bin/pg-gql-server")], stdout=sink, stderr=sink, env={
                "PATH": os.environ["PATH"], "PG_GQL_DB_HOST": "127.0.0.1", "PG_GQL_DB_PORT": port(db, 5432), "PG_GQL_DB_USER": "pggql", "PG_GQL_DB_NAME": "pggql",
                "PG_GQL_DB_PASSWORD": password, "PG_GQL_LISTEN_HOST": "127.0.0.1", "PG_GQL_LISTEN_PORT": listen, "PG_GQL_ADMIN_SECRET": secret,
                # One connection, so that every write meets what the last one left.
                "PG_GQL_TRACKED_TABLES": "item", "PG_GQL_POOL_SIZE": "1"})
        scope.callback(server.wait, timeout=10)
        scope.callback(server.terminate)
        wait(lambda: server.poll() is not None or http_ok(f"http://127.0.0.1:{listen}/readyz"), "server")

        ids = iter(range(1, 10**6))

        def insert(size="1", id=None):
            id = next(ids) if id is None else id
            answer = post(f"http://127.0.0.1:{listen}/v1/graphql", {
                "query": "mutation($id: Int!, $size: Int!) { insert_item_one(object: {id: $id, name: \"n\", size: $size}) { id size } }",
                "variables": {"id": id, "size": size}}, {"x-hasura-admin-secret": secret})["body"]
            return id, answer

        def right(size=1):
            id, answer = insert(size)
            assert answer == {"data": {"insert_item_one": {"id": id, "size": size}}}, answer
            assert psql(f"SELECT count(*) FROM made WHERE item_id = {id}") == "1", "written other than once"

        def code(answer):
            return answer["errors"][0]["extensions"]["code"]

        for _ in range(8):
            right()
        assert psql("SELECT kept FROM made ORDER BY id DESC LIMIT 1") == "1", "the write is not kept"

        # A value refused is refused once more, and the statement still serves.
        id, answer = insert(id=1)
        assert code(answer) == "constraint-violation", answer
        _, answer = insert(2_000_000_000)
        assert "errors" in answer, answer
        right()

        # Changed under the statement: its columns, the type of one, the table itself.
        before = int(psql("SELECT count(*) FROM item"))
        for change in ("ALTER TABLE item ADD COLUMN extra text DEFAULT 'x'",
                       "ALTER TABLE item ALTER COLUMN size TYPE bigint",
                       "ALTER TABLE item ALTER COLUMN size TYPE numeric",
                       "ALTER TABLE item ALTER COLUMN size TYPE smallint",
                       "ALTER TABLE item RENAME TO gone; CREATE TABLE item (LIKE gone INCLUDING ALL); INSERT INTO item SELECT * FROM gone; DROP TABLE gone; "
                       "CREATE TRIGGER noted AFTER INSERT ON item FOR EACH ROW EXECUTE FUNCTION note_made()"):
            psql(change)
            for _ in range(3):
                right()
                before += 1
        assert int(psql("SELECT count(*) FROM item")) == before

        # Gone from the server, as behind a pooler that knows nothing of them.
        psql("CREATE OR REPLACE FUNCTION note_made() RETURNS trigger LANGUAGE plpgsql AS "
             "$$ BEGIN INSERT INTO made (item_id, kept) SELECT NEW.id, count(*) FROM pg_prepared_statements WHERE statement LIKE 'WITH mutated%'; IF NEW.size = 7 THEN DEALLOCATE ALL; END IF; RETURN NEW; END $$")
        for size in (7, 1, 1, 7, 1, 1):
            right(size)

        # The connection lost between two writes.
        psql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE pid <> pg_backend_pid() AND application_name <> 'psql' AND datname = 'pggql'")
        wait(lambda: "data" in insert()[1], "the server's next connection")
        for _ in range(4):
            right()
        print("kept writes passed: each made once, through changed types, a new table, lost statements and a lost connection")


if __name__ == "__main__":
    main()
