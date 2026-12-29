"""Asynchronous actions (G5.01): who reads a result, and what a stopped, killed
or second server does to a call on its way.

    zig build && python3 test/mutation/action_delivery_e2e.py
"""
import contextlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import threading
import time
import uuid

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test", "test/replay"):
    sys.path.insert(0, str(ROOT / directory))
from bind import bind  # noqa: E402
import replay  # noqa: E402

CALLS = []
# A call for a held order waits here until the test lets it go.
RELEASE = threading.Event()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        sku = body["input"]["sku"]
        key = self.headers.get("idempotency-key")
        CALLS.append({"sku": sku, "key": key, "body": body, "cookie": self.headers.get("cookie")})
        first = sum(c["sku"] == sku for c in CALLS) == 1
        if sku.startswith("hold") and first:
            RELEASE.wait(30)
        if sku.startswith("slow"):
            time.sleep(2)
        data = json.dumps({"id": 1, "note": sku}).encode()
        with contextlib.suppress(OSError):
            self.send_response(200)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)


def metadata(handler):
    action = {"operation": "mutation", "kind": "asynchronous", "arguments": [{"name": "sku", "type": "String!"}],
              "output": "Placed!", "url": handler, "roles": ["user", "other"], "timeout_seconds": 3,
              "forward_client_headers": True}
    return {"version": 1, "tables": ["todo"],
            "roles": [{"name": r, "select": [{"collection": "todo", "columns": ["id"], "predicate": {}}]} for r in ("user", "other")],
            "action_types": [{"name": "Placed", "kind": "object",
                              "fields": [{"name": "id", "type": "Int!"}, {"name": "note", "type": "String!"}]}],
            "actions": [dict(action, name="place"), dict(action, name="place_again", idempotent=True),
                        dict(action, name="place_late", timeout_seconds=30), dict(action, name="place_late_again", timeout_seconds=30, idempotent=True),
                        dict(action, name="unreachable", url="http://127.0.0.1:1/")]}


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    password, key = secrets.token_hex(16), secrets.token_hex(32)
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        scope.callback(server.shutdown)
        scope.callback(RELEASE.set)
        db = replay.docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                           "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(replay.docker, "rm", "-f", "-v", db)
        replay.wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]
                                           ).returncode == 0, "database startup")

        def psql(sql):
            return replay.docker("exec", "-i", db, "psql", "-qtA", "-v", "ON_ERROR_STOP=1", "-U", "pggql", "-d", "app", "-c", sql)

        replay.docker("exec", db, "psql", "-q", "-U", "pggql", "-d", "pggql", "-c", "CREATE DATABASE app")
        psql("CREATE TABLE todo (id serial PRIMARY KEY)")
        db_port = replay.port(db, 5432)
        bind("app", "127.0.0.1", db_port, "pggql", password)

        file = Path(directory) / "metadata.json"
        file.write_text(json.dumps(metadata(f"http://127.0.0.1:{server.server_address[1]}/")))
        clean = {k: v for k, v in os.environ.items() if not k.startswith("PG")}
        environment = dict(clean, PG_GQL_DB_PORT=db_port, PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app",
                           PG_GQL_ADMIN_SECRET=key, PG_GQL_METADATA_FILE=str(file), PG_GQL_LISTEN_HOST="127.0.0.1")
        log = open(Path(directory) / "server.log", "w+")
        scope.callback(log.close)

        def start():
            chosen = replay.free_port()
            process = subprocess.Popen([ROOT / "zig-out/bin/pg-gql-server"], stdout=subprocess.DEVNULL, stderr=log,
                                       env=dict(environment, PG_GQL_LISTEN_PORT=chosen))
            scope.callback(process.wait, timeout=30)
            scope.callback(process.kill)
            url = "http://127.0.0.1:" + chosen
            replay.wait(lambda: process.poll() is None and replay.http_ok(url + "/readyz"), "pg-gql startup")
            return process, url + "/v1/graphql"

        def ask(url, query, role="user", user="u1", **extra):
            headers = {"x-hasura-admin-secret": key, "x-hasura-role": role, "x-hasura-user-id": user, **extra}
            return replay.post(url, {"query": query}, headers)["body"]

        def submit(url, action, sku, **who):
            answer = ask(url, 'mutation { %s(sku: "%s") }' % (action, sku), **who)
            assert "data" in answer, (answer, log.seek(0), log.read()[-1500:])
            ident = answer["data"][action]
            uuid.UUID(ident)
            return ident

        def read(url, action, ident, **who):
            answer = ask(url, '{ %s(id: "%s") { id output { id note } errors } }' % (action, ident), **who)
            assert "errors" not in answer, answer
            return answer["data"][action]

        def finished(url, action, ident, **who):
            deadline = time.time() + 40
            while True:
                found = read(url, action, ident, **who)
                if found["output"] or found["errors"]:
                    return found
                assert time.time() < deadline, found
                time.sleep(0.2)

        def sent(sku):
            return [c for c in CALLS if c["sku"] == sku]

        process, url = start()

        # Only who asked, with the session it asked with, reads a result.
        ident = submit(url, "place", "own", cookie="session=t")
        assert finished(url, "place", ident)["output"] == {"id": 1, "note": "own"}
        assert sent("own")[0]["key"] == ident and sent("own")[0]["cookie"] == "session=t"
        assert read(url, "place", ident, user="u2") is None
        assert read(url, "place", ident, role="other") is None
        assert read(url, "place", ident, **{"x-hasura-team": "1"}) is None
        assert read(url, "place", ident, role="admin")["output"]
        assert read(url, "place", str(uuid.uuid4())) is None
        assert read(url, "place_again", ident) is None, "another action's call"
        keyed = ask(url, 'mutation { place(sku: "keyed") }', **{"idempotency-key": "k"})
        assert "Idempotency-Key" in keyed["errors"][0]["message"] and not sent("keyed"), keyed

        failed = finished(url, "unreachable", submit(url, "unreachable", "gone"))
        assert failed["errors"] == {"code": "unexpected", "error": "internal error", "path": "$"}, failed

        # Two servers on one database send each call once.
        second, other = start()
        calls = {submit(url if i % 2 else other, "place", "many%d" % i): "many%d" % i for i in range(20)}
        for ident, sku in calls.items():
            assert finished(other, "place", ident)["output"]["note"] == sku
            assert len(sent(sku)) == 1, sent(sku)
        second.terminate()
        second.wait(timeout=30)

        # A stop waits for what is in flight.
        ident = submit(url, "place", "slow")
        replay.wait(lambda: sent("slow"), "delivery")
        process.terminate()
        assert process.wait(timeout=30) == 0, (process.returncode, log.seek(0), log.read()[-900:])
        process, url = start()
        assert finished(url, "place", ident)["output"]["note"] == "slow"
        assert len(sent("slow")) == 1

        # Killed while sending: nobody knows whether the handler acted.
        unknown = submit(url, "place", "hold-once")
        again = submit(url, "place_again", "hold-twice")
        replay.wait(lambda: sent("hold-once") and sent("hold-twice"), "delivery")
        process.kill()
        process.wait(timeout=30)
        RELEASE.set()
        process, url = start()
        assert read(url, "place", unknown) == {"id": unknown, "output": None, "errors": None}
        failed = finished(url, "place", unknown)
        assert failed["errors"] == {"code": "unexpected", "error": "delivery outcome unknown", "path": "$"}, failed
        assert len(sent("hold-once")) == 1, "sent again"
        assert finished(url, "place_again", again)["output"]["note"] == "hold-twice"
        assert [c["key"] for c in sent("hold-twice")] == [again, again], sent("hold-twice")

        # A stop that outlasts its wait is no different: nobody knows either.
        RELEASE.clear()
        unknown = submit(url, "place_late", "hold-stop-once")
        again = submit(url, "place_late_again", "hold-stop-twice")
        replay.wait(lambda: sent("hold-stop-once") and sent("hold-stop-twice"), "delivery")
        process.terminate()
        assert process.wait(timeout=30) == 0, (process.returncode, log.seek(0), log.read()[-900:])
        RELEASE.set()
        # As if the time had passed until their leases lapse.
        assert psql("UPDATE pggql_control.action_call SET claimed_until = claimed_until - interval '1 hour' WHERE status = 'sending'"
                    " RETURNING action").splitlines() == ["place_late", "place_late_again"], psql("SELECT action, status, errors FROM pggql_control.action_call")
        process, url = start()
        failed = finished(url, "place_late", unknown)
        assert failed["errors"] == {"code": "unexpected", "error": "delivery outcome unknown", "path": "$"}, failed
        assert finished(url, "place_late_again", again)["output"]["note"] == "hold-stop-twice"
        assert len(sent("hold-stop-once")) == 1 and [c["key"] for c in sent("hold-stop-twice")] == [again, again]

        # Nothing sent is kept once a call is over.
        assert psql("SELECT count(*) FROM pggql_control.action_call WHERE payload IS NOT NULL OR headers IS NOT NULL") == "0"
        assert psql("SELECT count(*) FROM pggql_control.action_call WHERE status NOT IN ('done', 'error')") == "0"
        process.terminate()
        process.wait(timeout=30)

        # Without somewhere to keep calls, the server does not start.
        psql("DROP TABLE pggql_control.action_call")
        chosen = replay.free_port()
        refused = subprocess.run([ROOT / "zig-out/bin/pg-gql-server"], capture_output=True, text=True, timeout=30,
                                 env=dict(environment, PG_GQL_LISTEN_PORT=chosen))
        assert refused.returncode != 0 and "ActionStoreUnavailable" in refused.stderr, refused.stderr[-600:]
    print("action delivery passed: ownership, two servers, graceful stop and a kill mid-delivery")


if __name__ == "__main__":
    main()
