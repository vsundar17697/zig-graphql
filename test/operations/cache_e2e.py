"""Cached answers (G6.03): a `@cached` query's result and what the
authentication hook said, on two replicas. Nothing is another caller's, nothing
outlives its time or its revision, and a failure is not kept.

    zig build && python3 test/operations/cache_e2e.py
"""
import contextlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test", "test/replay"):
    sys.path.insert(0, str(ROOT / directory))
from bind import bind  # noqa: E402
import replay  # noqa: E402

BIN = ROOT / "zig-out/bin"
ASKED = []
# What the hook answers each token: (status, role, user, Cache-Control).
SESSIONS = {}
DOWN = threading.Event()


class Hook(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        token = self.headers.get("authorization", "")
        ASKED.append(token)
        status, role, user, control = SESSIONS.get(token, (401, "", "", None))
        if DOWN.is_set():
            status = 500
        data = json.dumps({"x-hasura-role": role, "x-hasura-user-id": user}).encode()
        self.send_response(status)
        if control:
            self.send_header("cache-control", control)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def grant(columns):
    return [{"collection": "note", "columns": columns,
             "predicate": {"owner": {"_eq": {"session": "x-hasura-user-id"}}}}]


def metadata(columns):
    return {"version": 1, "tables": ["note"],
            "roles": [{"name": "reader", "select": grant(columns)}, {"name": "other", "select": grant(columns)}]}


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Hook)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        scope.callback(server.shutdown)
        directory = Path(temporary)
        password, secret = secrets.token_hex(16), secrets.token_hex(32)
        db = replay.docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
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
        psql("CREATE TABLE note (id int PRIMARY KEY, owner text NOT NULL, body text NOT NULL);"
             "INSERT INTO note VALUES (1, 'ann', 'first'), (2, 'bob', 'other')")
        bind("app", "127.0.0.1", db_port, "pggql", password)
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        environment = dict(clean, PG_GQL_DB_PORT=db_port, PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app",
                           PG_GQL_ADMIN_SECRET=secret, PG_GQL_LISTEN_HOST="127.0.0.1")
        path = directory / "metadata.json"
        path.write_text(json.dumps(metadata(["id", "owner", "body"])))

        def serve(**more):
            port, management = replay.free_port(), replay.free_port()
            log = open(directory / f"server-{port}.log", "w+")
            scope.callback(log.close)
            process = subprocess.Popen([BIN / "pg-gql-server"], stdout=subprocess.DEVNULL, stderr=log, env=dict(
                environment, PG_GQL_METADATA_FILE=str(path), PG_GQL_LISTEN_PORT=port, PG_GQL_MANAGEMENT_PORT=management, **more))
            scope.callback(process.wait, timeout=30)
            scope.callback(process.kill)
            replay.wait(lambda: process.poll() is None and replay.http_ok(f"http://127.0.0.1:{management}/readyz"), "server")

            def send(url, body, headers):
                request = urllib.request.Request(url, data=None if body is None else json.dumps(body).encode(), headers=headers)
                try:
                    with urllib.request.urlopen(request, timeout=20) as answer:
                        return answer.status, json.loads(answer.read())
                except urllib.error.HTTPError as refused:
                    return refused.code, json.loads(refused.read())

            def ask(query, user="ann", role="reader", variables=None, **headers):
                sent = dict({"content-type": "application/json", "x-hasura-admin-secret": secret, "x-hasura-role": role,
                             "x-hasura-user-id": user}, **headers)
                body = query if isinstance(query, list) else {"query": query, "variables": variables}
                return send(f"http://127.0.0.1:{port}/v1/graphql", body, sent)[1]

            def hooked(token, query="{ note { body } }", **headers):
                sent = dict({"content-type": "application/json", "authorization": token}, **headers)
                status, answer = send(f"http://127.0.0.1:{port}/v1/graphql", {"query": query}, sent)
                return status, answer.get("data")

            def operator(body=None):
                return send(f"http://127.0.0.1:{management}/revision", body, {"x-hasura-admin-secret": secret})

            def metric(name):
                request = urllib.request.Request(f"http://127.0.0.1:{management}/metrics", headers={"x-hasura-admin-secret": secret})
                with urllib.request.urlopen(request, timeout=20) as answer:
                    return int([line for line in answer.read().decode().splitlines() if line.startswith(name + " ")][0].split()[1])

            return ask, hooked, operator, metric

        CACHED = "query @cached(ttl: 3) { note(order_by: {id: asc}) { body } }"
        PLAIN = "{ note(order_by: {id: asc}) { body } }"

        def bodies(answer):
            assert "errors" not in answer, answer
            return [row["body"] for row in answer["data"]["note"]]

        replicas = [serve(), serve()]
        first, second = replicas[0][0], replicas[1][0]
        began = time.monotonic()
        assert bodies(first(CACHED)) == ["first"] and bodies(second(CACHED)) == ["first"], (first(CACHED), second(CACHED))
        psql("UPDATE note SET body = 'second' WHERE id = 1")
        for ask in (first, second):
            assert bodies(ask(CACHED)) == ["first"] and bodies(ask(PLAIN)) == ["second"]
            # Another caller, role, header, variable or document has its own.
            assert bodies(ask(CACHED, user="bob")) == ["other"]
            assert bodies(ask(CACHED, role="other")) == ["second"]
            assert bodies(ask(CACHED, **{"x-hasura-team": "a"})) == ["second"]
        by_key = "query One($id: Int!) @cached { note_by_pk(id: $id) { body } }"
        assert first(by_key, variables={"id": 1})["data"] == {"note_by_pk": {"body": "second"}}
        assert first(by_key, variables={"id": 2})["data"] == {"note_by_pk": None}
        assert replicas[0][3]("pg_gql_cache_hits_total") == 1
        batch = first([{"query": CACHED}, {"query": CACHED}])
        assert [bodies(answer) for answer in batch] == [["first"], ["first"]], batch
        assert time.monotonic() - began < 3, "the machine is too slow for this check"

        # Its time passes; `refresh` does not wait for it.
        time.sleep(3.5 - (time.monotonic() - began))
        assert bodies(first(CACHED)) == ["second"] and bodies(second(CACHED)) == ["second"]
        psql("UPDATE note SET body = 'third' WHERE id = 1")
        assert bodies(first(CACHED)) == ["second"]
        assert bodies(first(CACHED.replace("ttl: 3", "ttl: 3, refresh: true"))) == ["third"]

        # The time may be a variable, and one time's answer is another's.
        asked = "query Q($t: Int!) @cached(ttl: $t) { note(where: {id: {_eq: 1}}) { body } }"
        assert bodies(first(asked, variables={"t": 60})) == ["third"]
        psql("UPDATE note SET body = 'third, again' WHERE id = 1")
        assert bodies(first(asked, variables={"t": 60})) == ["third"]
        psql("UPDATE note SET body = 'third' WHERE id = 1")

        # An error is not an answer to keep.
        failing = "query @cached { note(where: {id: {_eq: 1}}, limit: -1) { body } }"
        assert first(failing)["errors"] and first(failing)["errors"]

        for refused in ("query @cached(ttl: 0) { note { id } }", "query @cached(ttl: 301) { note { id } }",
                        "query @cached(other: 1) { note { id } }", "query Q($t: Int!) @cached(ttl: $t) { note { id } }",
                        "mutation @cached { delete_note(where: {}) { affected_rows } }", "query @cached @cached { note { id } }",
                        "query @fresh { note { id } }", "{ note { id @cached } }"):
            answer = first(refused, variables={"t": 301} if "$t" in refused else None)
            assert answer.get("errors") and "data" not in answer, (refused, answer)
        assert psql("SELECT count(*) FROM note") == "2"

        # A new revision forgets: what a role may no longer read is not served.
        visible = "query @cached(ttl: 300) { note { body } }"
        assert bodies(first(visible)) == ["third"]
        psql("UPDATE note SET body = 'fourth' WHERE id = 1")
        assert bodies(first(visible)) == ["third"]
        assert bodies(second(visible)) == ["fourth"]
        psql("UPDATE note SET body = 'fifth' WHERE id = 1")

        def activate(columns):
            for _, _, operator, _ in replicas:
                status, current = operator()
                assert status == 200, current
                status, answer = operator({"expected": current["revision"], "metadata": metadata(columns)})
                assert status == 200, answer

        activate(["id"])
        assert first(visible)["errors"] and second(visible)["errors"], "the hidden column"
        activate(["id", "owner", "body"])
        assert bodies(first(visible)) == ["fifth"] and bodies(second(visible)) == ["fifth"]
        # A replica that lost its cache reads afresh.
        psql("UPDATE note SET body = 'fourth' WHERE id = 1")
        assert bodies(first(visible)) == ["fifth"] and bodies(serve()[0](visible)) == ["fourth"]

        # The hook's answer is used again only as long as it says.
        ask_hook = [serve(PG_GQL_AUTH_HOOK=f"http://127.0.0.1:{server.server_port}/auth") for _ in range(2)]
        one, two = ask_hook[0][1], ask_hook[1][1]
        SESSIONS["Bearer kept"] = (200, "reader", "ann", "private, max-age=3")
        SESSIONS["Bearer bob"] = (200, "reader", "bob", "max-age=3")
        SESSIONS["Bearer each"] = (200, "reader", "ann", None)
        SESSIONS["Bearer never"] = (200, "reader", "ann", "max-age=60, no-store")
        began = time.monotonic()
        for hooked in (one, two):
            for _ in range(3):
                assert hooked("Bearer kept", traceparent=f"00-{secrets.token_hex(16)}-{secrets.token_hex(8)}-01")[1] \
                    == {"note": [{"body": "fourth"}]}
        assert ASKED.count("Bearer kept") == 2, ASKED
        assert ask_hook[0][3]("pg_gql_auth_cache_hits_total") == 2
        assert one("Bearer bob")[1] == {"note": [{"body": "other"}]}
        # A header the hook sees makes another request of it.
        one("Bearer kept", **{"x-tenant": "b"})
        assert ASKED.count("Bearer kept") == 3
        for token in ("Bearer each", "Bearer never", "Bearer nobody"):
            one(token)
            one(token)
            assert ASKED.count(token) == 2, (token, ASKED)
        # Down, it is believed until the time it gave; revoked, the same.
        DOWN.set()
        assert one("Bearer kept")[0] == 200 and one("Bearer each")[0] == 503
        DOWN.clear()
        SESSIONS["Bearer kept"] = (401, "", "", None)
        assert one("Bearer kept")[0] == 200
        assert time.monotonic() - began < 3, "the machine is too slow for this check"
        time.sleep(3.5 - (time.monotonic() - began))
        assert one("Bearer kept")[0] == 401 and two("Bearer kept")[0] == 401
    print("caches passed: per caller, per revision, expiry, refresh and the hook's own times")


if __name__ == "__main__":
    main()
