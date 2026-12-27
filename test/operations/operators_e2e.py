"""Operator access (G6.05): people signed in by the operator's identity
provider and services with their own tokens do what their scopes allow and no
more, lose it when it is taken away, and every change is recorded or not made.

    zig build && python3 test/operations/operators_e2e.py
"""
import contextlib
import hashlib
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
for directory in ("test", "test/replay", "test/http"):
    sys.path.insert(0, str(ROOT / directory))
from auth_e2e import AUDIENCE, ISSUER, Signer  # noqa: E402
from bind import bind  # noqa: E402
import replay  # noqa: E402

BIN = ROOT / "zig-out/bin"
KEYS, DOWN = [], threading.Event()


class Provider(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        data = json.dumps({"keys": KEYS}).encode()
        self.send_response(500 if DOWN.is_set() else 200)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Provider)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        scope.callback(server.shutdown)
        directory = Path(temporary)
        password, secret = secrets.token_hex(16), secrets.token_hex(32)
        signer = Signer(temporary, "ops", "RS256")
        stranger = Signer(temporary, "stranger", "RS256")
        KEYS.append(signer.jwk)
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
        psql("CREATE TABLE todo (id int PRIMARY KEY)")
        bind("app", "127.0.0.1", db_port, "pggql", password)
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        environment = dict(clean, PG_GQL_DB_PORT=db_port, PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app",
                           PG_GQL_ADMIN_SECRET=secret, PG_GQL_LISTEN_HOST="127.0.0.1")
        declared = {"version": 1, "tables": ["todo"], "event_triggers": [
            {"name": "added", "table": "todo", "insert": {}, "url": "http://127.0.0.1:9/events", "manual": True}]}
        metadata = directory / "metadata.json"
        metadata.write_text(json.dumps(declared))
        targets = directory / "targets.json"
        targets.write_text(json.dumps({"main": {"host": "127.0.0.1", "port": int(db_port), "user": "pggql", "database": "app"}}))

        def run(*args, **more):
            done = subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=60,
                                  env=dict(environment, PGPASSWORD=password, **more))
            assert done.returncode == 0, done.stdout + done.stderr[-1500:]

        catalog, plain = directory / "catalog.json", directory / "plain.json"
        plain.write_text(json.dumps({"version": 1, "tables": ["todo"]}))
        run(BIN / "pg-gql-server", PG_GQL_METADATA_FILE=str(plain), PG_GQL_EXPORT_SCHEMA_FILE=str(catalog))
        (directory / "migrations").mkdir()
        run(BIN / "pg-gql", "event-triggers", metadata, catalog, directory / "migrations", "0001_events")
        run(BIN / "pg-gql", "migrate", ROOT / "test/fixtures/project.json", targets, directory / "migrations")

        tokens = {name: secrets.token_urlsafe(32) for name in ("scraper", "viewer", "expired")}
        operators = directory / "operators.json"

        def service_users(*names):
            scopes = {"scraper": ["metrics"], "viewer": ["read"], "expired": ["metrics", "read", "operate", "deploy"]}
            operators.write_text(json.dumps({"operators": [
                {"name": name, "token_sha256": hashlib.sha256(tokens[name].encode()).hexdigest(), "scopes": scopes[name],
                 "expires_at": int(time.time()) + (-1 if name == "expired" else 3600)} for name in names]}))

        service_users("scraper", "viewer", "expired")

        def serve(fails=False):
            public, management = replay.free_port(), replay.free_port()
            log = open(directory / f"server-{public}.log", "w+")
            scope.callback(log.close)
            # Beyond loopback, where every route asks who is there.
            process = subprocess.Popen([BIN / "pg-gql-server"], stdout=subprocess.DEVNULL, stderr=log, env=dict(
                environment, PG_GQL_METADATA_FILE=str(metadata), PG_GQL_LISTEN_PORT=public, PG_GQL_MANAGEMENT_PORT=management,
                PG_GQL_MANAGEMENT_HOST="0.0.0.0", PG_GQL_OPERATORS_PATH=str(operators),
                PG_GQL_OPERATOR_JWKS_URL=f"http://127.0.0.1:{server.server_port}/jwks",
                PG_GQL_OPERATOR_JWT_ISSUER=ISSUER, PG_GQL_OPERATOR_JWT_AUDIENCE=AUDIENCE, PG_GQL_JWT_JWKS_REFRESH_SECONDS="1"))
            scope.callback(process.wait, timeout=30)
            scope.callback(process.kill)
            if fails:
                assert process.wait(timeout=30) != 0
                log.seek(0)
                return log.read()
            replay.wait(lambda: process.poll() is None and replay.http_ok(f"http://127.0.0.1:{management}/healthz"), "server")
            return public, management

        text = operators.read_text()
        operators.write_text("{}")
        assert "InvalidOperatorsFile" in serve(fails=True)
        operators.write_text(text)
        public, management = serve()

        def call(path, token=None, body=None, admin=False, port=None):
            headers = {"content-type": "application/json"}
            if token:
                headers["authorization"] = "Bearer " + token
            if admin:
                headers["x-hasura-admin-secret"] = secret
            request = urllib.request.Request(f"http://127.0.0.1:{port or management}{path}",
                                             data=None if body is None else json.dumps(body).encode(), headers=headers)
            try:
                with urllib.request.urlopen(request, timeout=20) as answer:
                    return answer.status, answer.read().decode()
            except urllib.error.HTTPError as refused:
                return refused.code, refused.read().decode()

        def person(scopes, signer=signer, **changed):
            return signer.token(scope=scopes, **changed)

        def queued():
            return int(psql("SELECT count(*) FROM pggql_control.event"))

        def revision():
            return json.loads(call("/revision", admin=True)[1])["revision"]

        def deploy(token=None, **how):
            return call("/revision", token, {"expected": revision(), "metadata": declared}, **how)

        invoke = {"trigger": "added", "payload": 1}
        reads = ("/revision", "/events", "/operations", "/audit", "/schema", "/capabilities")
        # A service does what it was given: nothing includes anything else.
        assert call("/metrics", tokens["scraper"])[0] == 200
        assert call("/metrics")[0] == 401 and call("/metrics", tokens["viewer"])[0] == 403
        for path in reads:
            assert call(path, tokens["viewer"])[0] == 200, path
            assert call(path, tokens["scraper"])[0] == 403, path
        for token in (tokens["scraper"], tokens["viewer"]):
            assert call("/events/invoke", token, invoke)[0] == 403 and deploy(token)[0] == 403
        assert call("/metrics", tokens["expired"])[0] == 401 and call("/revision", tokens["expired"])[0] == 401
        assert call("/metrics", "nothing")[0] == 401
        assert queued() == 0

        # A person has the scopes the provider signed, and no data.
        operate, ship = person("openid pggql:operate"), person("pggql:deploy pggql:read")
        assert call("/events/invoke", operate, invoke)[0] == 200 and queued() == 1
        assert deploy(operate)[0] == 403 and call("/revision", operate)[0] == 403
        assert deploy(ship)[0] == 200
        assert call("/events/invoke", ship, invoke)[0] == 403
        assert call("/query", ship, {"collection": "todo"})[0] == 403
        for refused in (person("pggql:read", aud="another"), person("pggql:read", iss="https://else.test"),
                        person("pggql:read", exp=int(time.time()) - 1), person("pggql:read", signer=stranger),
                        person("pggql:read", signature=b""), person("pggql:read", sub="")):
            assert call("/revision", refused)[0] == 401
        assert call("/revision", person(None))[0] == 401 and call("/revision", person("admin"))[0] == 403
        # Neither is a caller of the application's.
        for token in (ship, tokens["viewer"]):
            assert call("/v1/graphql", token, {"query": "{ todo { id } }"}, port=public)[0] in (401, 403)
        assert call("/revision", ship, admin=True)[0] == 401
        assert deploy(admin=True)[0] == 200

        # The provider away, its known keys are still believed, and no others.
        DOWN.set()
        KEYS.append(stranger.jwk)
        time.sleep(2.5)
        assert call("/revision", person("pggql:read"))[0] == 200
        assert call("/revision", person("pggql:read", signer=stranger))[0] == 401
        DOWN.clear()
        replay.wait(lambda: call("/revision", person("pggql:read", signer=stranger))[0] == 200, "the new key")

        # Taken away, it is gone at the next request.
        service_users("viewer")
        assert call("/metrics", tokens["scraper"])[0] == 401 and call("/revision", tokens["viewer"])[0] == 200
        operators.write_text("not json")
        assert call("/revision", tokens["viewer"])[0] == 401 and call("/revision", admin=True)[0] == 200
        service_users("viewer")

        # Every change is on record with who made it and how it ended; a
        # refusal for want of a scope is not a change.
        def recorded():
            # How a change ended is written once it has been answered.
            replay.wait(lambda: json.loads(call("/audit", tokens["viewer"])[1])[0]["status"] is not None, "the last change's end")
            return json.loads(call("/audit", tokens["viewer"])[1])

        entries = recorded()
        assert [(e["actor"], e["path"], e["status"]) for e in reversed(entries)] == [
            ("user:u1", "/events/invoke", 200), ("user:u1", "/revision", 200), ("admin", "/revision", 200)], entries
        assert call("/events/invoke", operate, {"trigger": "absent", "payload": 1})[0] == 404
        assert recorded()[0]["status"] == 404

        # What cannot be recorded is not done.
        holder = subprocess.Popen([*command, "app"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        holder.stdin.write("BEGIN; LOCK TABLE pggql_control.admin_audit IN EXCLUSIVE MODE; SELECT 'held';\n")
        holder.stdin.flush()
        assert holder.stdout.readline().strip() == "held"
        before = queued()
        assert call("/events/invoke", operate, invoke)[0] == 503 and queued() == before
        holder.stdin.close()
        holder.wait(timeout=30)
        assert call("/events/invoke", operate, invoke)[0] == 200 and queued() == before + 1
    print("operator access passed: scopes, sign-in, service users, revocation, provider outage and audit")


if __name__ == "__main__":
    main()
