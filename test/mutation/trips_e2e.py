"""A write takes two trips to PostgreSQL: all of it, and its COMMIT. Cut off at any
point, it says truly whether it may have been made (docs/decisions/0053).

    zig build && python3 test/mutation/trips_e2e.py
"""
import contextlib
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[2]
for place in ("test", "test/replay", "test/cli"):
    sys.path.insert(0, str(ROOT / place))
from bind import bind  # noqa: E402
from replay import POSTGRES, docker, free_port, http_ok, port, post, wait  # noqa: E402
from tenant_isolation_e2e import grant, token  # noqa: E402

DDL = """
CREATE TABLE person (id int PRIMARY KEY, name text NOT NULL);
CREATE TABLE note (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, person_id int NOT NULL REFERENCES person, body text NOT NULL, likes int NOT NULL DEFAULT 0);
INSERT INTO person VALUES (1, 'ann'), (2, 'bob');
INSERT INTO note (person_id, body) VALUES (1, 'first');
"""
ONE = 'insert_note_one(object: {person_id: 1, body: $body}) { id }'
MANY = 'insert_note(objects: [{person_id: 1, body: $body}, {person_id: 2, body: $body}]) { affected_rows }'
LIKE = 'update_note_by_pk(pk_columns: {id: 1}, _inc: {likes: 1}) { likes }'
FORGET = 'delete_note(where: {body: {_eq: $body}}) { affected_rows }'


class Link:
    """Between a server and PostgreSQL. A trip begins each time the server speaks
    after it has been answered."""

    def __init__(self, database):
        self.database, self.trips, self.cut = database, 0, None
        self.listener = socket.create_server(("127.0.0.1", 0))
        self.port = str(self.listener.getsockname()[1])
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        while True:
            try:
                server, _ = self.listener.accept()
            except OSError:
                return
            threading.Thread(target=self.carry, args=(server, socket.create_connection(("127.0.0.1", self.database))), daemon=True).start()

    def carry(self, server, database):
        """`cut` is how many trips from now the link breaks, and whether PostgreSQL still
        gets that one, whose answer is then lost."""
        for side in (server, database):
            side.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        state = {"answered": True, "lost": False}

        def back():
            with contextlib.suppress(OSError):
                while data := database.recv(1 << 20):
                    state["answered"] = True
                    if state["lost"]:
                        break
                    server.sendall(data)
            end()

        def end():
            for side in (server, database):
                with contextlib.suppress(OSError):
                    side.shutdown(socket.SHUT_RDWR)

        threading.Thread(target=back, daemon=True).start()
        with contextlib.suppress(OSError):
            while data := server.recv(1 << 20):
                if state["answered"]:
                    self.trips += 1
                    if self.cut:
                        left, reaches = self.cut
                        self.cut = (left - 1, reaches) if left > 1 else None
                        if left == 1:
                            if not reaches:
                                break
                            state["lost"] = True
                state["answered"] = False
                database.sendall(data)
        if not state["lost"]:
            end()


def main():
    password, secret = secrets.token_hex(24), secrets.token_hex(24)
    clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        directory = Path(directory)
        db = docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + password, POSTGRES)
        scope.callback(docker, "rm", "-f", "-v", db)
        wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0, "database")

        def psql(sql):
            return subprocess.run(["docker", "exec", "-i", db, "psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-U", "pggql"],
                                  input=sql, text=True, check=True, capture_output=True, timeout=60).stdout.strip()

        psql(DDL)
        bind("pggql", "127.0.0.1", port(db, 5432), "pggql", password)
        tenancy, metadata, key = directory / "tenancy.json", directory / "metadata.json", secrets.token_hex(32)
        tenancy.write_text(json.dumps(dict(json.loads((ROOT / "test/fixtures/project.json").read_text()), serves="main",
                                           members=[{"issuer": "i", "subject": "main-user", "tenant": "main", "roles": ["member"]}])))
        metadata.write_text(json.dumps({"version": 1, "tables": ["person", "note"], "roles": [
            {"name": "member", "select": [grant("person", ["id", "name"]), grant("note", ["id", "person_id", "body", "likes"])]}]}))

        def serve(name, headers, **settings):
            link, listen, log = Link(int(port(db, 5432))), free_port(), directory / f"{name}.log"
            with log.open("w") as sink:
                server = subprocess.Popen([str(ROOT / "zig-out/bin/pg-gql-server")], stdout=sink, stderr=sink, env=dict(
                    clean, PG_GQL_DB_HOST="127.0.0.1", PG_GQL_DB_PORT=link.port, PG_GQL_DB_NAME="pggql", PG_GQL_DB_PASSWORD=password,
                    PG_GQL_ADMIN_SECRET=secret, PG_GQL_METADATA_FILE=str(metadata), PG_GQL_LISTEN_HOST="127.0.0.1", PG_GQL_LISTEN_PORT=listen,
                    # One connection, so that each request meets what the last one left.
                    PG_GQL_POOL_SIZE="1", **settings))
            scope.callback(server.wait, timeout=10)
            scope.callback(server.terminate)
            wait(lambda: server.poll() is not None or http_ok(f"http://127.0.0.1:{listen}/readyz"), name)
            assert server.poll() is None, log.read_text()

            def ask(fields, body="again", kind="mutation"):
                given = "($body: String!)" if "$body" in fields else ""
                return post(f"http://127.0.0.1:{listen}/v1/graphql", {"query": f"{kind}{given} {{ {fields} }}", "variables": {"body": body} if given else {}}, headers)["body"]

            return link, ask

        def fewest(link, ask, *request):
            """What a request takes once its statement is kept. The server may use the
            connection for itself in between, which only adds."""
            counted = []
            for _ in range(8):
                before = link.trips
                answer = ask(*request)
                assert "errors" not in answer, answer
                counted.append(link.trips - before)
            return min(counted)

        def written(body):
            return int(psql(f"SELECT count(*) FROM note WHERE body = '{body}'"))

        plain = serve("plain", {"x-hasura-admin-secret": secret})
        tenant = serve("tenant", {"authorization": "Bearer " + token(key, "main")}, PG_GQL_TENANCY_PATH=str(tenancy),
                       PG_GQL_JWT_PROVIDERS=json.dumps([{"issuer": "i", "audience": "a", "hs256_key": key}]))
        for name, server, first in (("plain", plain, 0), ("tenant", tenant, 1)):
            # A tenant's write first asks whether the tenant is still served from here.
            took = {fields: fewest(*server, fields) - first for fields in (ONE, MANY, LIKE, FORGET, f"a: {ONE} b: {LIKE}")}
            assert list(took.values()) == [2, 2, 2, 2, 3], (name, took)
            assert fewest(*server, "note(limit: 1) { id person_id }", "", "query") == 1, name

        # Every step of a write, lost on the way there and on the way back. A statement is
        # prepared when its connection meets it for the second time, and kept from then on.
        cases = 0
        for name, (link, ask), first in (("plain", plain, 0), ("tenant", tenant, 1)):
            for asked, trips in ((0, 2), (1, 3), (4, 2)):
                for step in range(1, first + trips + 1):
                    for reaches in (False, True):
                        case = f"{name}-asked-{asked}-step-{step}-{'answer' if reaches else 'request'}"
                        for _ in range(asked):
                            assert "errors" not in ask(ONE), case
                        link.cut = (step, reaches)
                        answer = ask(ONE, case)
                        assert link.cut is None, (case, answer)
                        committing = step == first + trips
                        assert [error["extensions"]["code"] for error in answer["errors"]] == ["commit-unknown" if committing else "postgres-error"], (case, answer)
                        # The next has a new connection, and is made once.
                        assert "errors" not in ask(MANY, case + "-next"), case
                        assert (written(case), written(case + "-next")) == (int(committing and reaches), 2), case
                        cases += 1
        assert psql("SELECT count(*) FROM pg_stat_activity WHERE state LIKE 'idle in transaction%'") == "0"
        print(f"trips passed: 2 for a write, 3 for a tenant's, 1 for a read; and {cases} writes cut off said truly whether they may have been made")


if __name__ == "__main__":
    main()
