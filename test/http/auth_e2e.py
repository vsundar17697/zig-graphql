"""Authentication across transports (G3.08): rotating admin secrets, anonymous
access, and RS256/ES256 tokens whose JWK set rotates under a running server.

    zig build && python3 test/http/auth_e2e.py
"""
import base64
import contextlib
import functools
import http.server
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
import replay  # noqa: E402

SEED = """
CREATE TABLE item (id int PRIMARY KEY, owner text NOT NULL);
INSERT INTO item VALUES (1, 'u1'), (2, 'u2'), (3, 'open');
"""
METADATA = {"version": 1, "tables": ["item"], "roles": [
    {"name": "user", "select": [{"collection": "item", "columns": ["id"],
                                 "predicate": {"owner": {"_eq": {"session": "x-hasura-user-id"}}}}]},
    {"name": "guest", "select": [{"collection": "item", "columns": ["id"],
                                  "predicate": {"owner": {"_eq": "open"}}}]},
    {"name": "worker", "select": [{"collection": "item", "columns": ["id"], "predicate": {},
                                   "insert_columns": ["id", "owner"], "insert_backend_only": True}]},
]}
ISSUER, AUDIENCE = "https://issuer.test", "pg-gql-test"
QUERY = "{ item(order_by: {id: asc}) { id } }"


def b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def openssl(*args, data=None):
    return subprocess.run(["openssl", *args], input=data, capture_output=True, check=True).stdout


class Signer:
    def __init__(self, directory, kid, algorithm):
        self.kid, self.algorithm = kid, algorithm
        self.path = str(Path(directory) / f"{kid}.pem")
        if algorithm == "RS256":
            openssl("genrsa", "-out", self.path, "2048")
            modulus = openssl("rsa", "-in", self.path, "-noout", "-modulus").decode().split("=")[1].strip()
            self.jwk = {"kty": "RSA", "kid": kid, "alg": "RS256", "use": "sig",
                        "n": b64(bytes.fromhex(modulus)), "e": "AQAB"}
        else:
            openssl("ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", self.path)
            text = openssl("ec", "-in", self.path, "-noout", "-text").decode()
            point = bytes.fromhex(re.sub(r"[^0-9a-f]", "", text.split("pub:")[1].split("ASN1")[0]))
            self.jwk = {"kty": "EC", "kid": kid, "crv": "P-256", "alg": "ES256",
                        "x": b64(point[1:33]), "y": b64(point[33:])}

    def sign(self, message):
        signature = openssl("dgst", "-sha256", "-sign", self.path, data=message)
        if self.algorithm == "RS256":
            return signature
        # OpenSSL writes DER; a token carries r and s at fixed width.
        offset, raw = 2 if signature[1] < 0x80 else 3, b""
        for _ in range(2):
            length = signature[offset + 1]
            raw += signature[offset + 2:offset + 2 + length].lstrip(b"\0").rjust(32, b"\0")
            offset += 2 + length
        return raw

    def token(self, *, header=None, signature=None, **changed):
        now = int(time.time())
        payload = {"iss": ISSUER, "aud": AUDIENCE, "exp": now + 300, "sub": "u1",
                   "https://hasura.io/jwt/claims": {"x-hasura-default-role": "user",
                                                    "x-hasura-allowed-roles": ["user"],
                                                    "x-hasura-user-id": "u1"}}
        payload.update(changed)
        head = {"alg": self.algorithm, "kid": self.kid, "typ": "JWT", **(header or {})}
        signed = f"{b64(json.dumps(head).encode())}.{b64(json.dumps(payload).encode())}"
        return f"{signed}.{b64(self.sign(signed.encode()) if signature is None else signature)}"


def request(url, headers, body=None):
    data = None if body is None else json.dumps(body).encode()
    found = urllib.request.Request(url, data, {"Content-Type": "application/json", **headers})
    try:
        with urllib.request.urlopen(found, timeout=15) as response:
            return response.status, json.loads(response.read())
    except urllib.error.HTTPError as error:
        with error:
            return error.code, json.loads(error.read())


def ids(response):
    status, body = response
    assert status == 200 and "errors" not in body, response
    return [row["id"] for row in body["data"]["item"]]


class Hook(http.server.BaseHTTPRequestHandler):
    """Answers by the bearer value, from the headers in either mode."""

    def log_message(self, *args):
        pass

    def do_GET(self):
        self.answer({k.lower(): v for k, v in self.headers.items()})

    def do_POST(self):
        self.answer(json.loads(self.rfile.read(int(self.headers["Content-Length"])))["headers"])

    def answer(self, headers):
        caller = headers.get("authorization", "").removeprefix("Bearer ")
        if caller == "slow":
            time.sleep(8)
        status, body = {
            "u2": (200, {"X-Hasura-Role": "user", "X-Hasura-User-Id": "u2"}),
            "admin": (200, {"X-Hasura-Role": "admin"}),
            "nobody": (200, {"X-Hasura-Role": "absent"}),
            "slow": (200, {"X-Hasura-Role": "user", "X-Hasura-User-Id": "u2"}),
            "broken": (500, {}),
        }.get(caller, (401, {}))
        data = json.dumps(body).encode()
        with contextlib.suppress(OSError):
            self.send_response(status)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)


def hooked(scope, directory, base, secret):
    hook = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Hook)
    hook.daemon_threads = True
    threading.Thread(target=hook.serve_forever, daemon=True).start()
    scope.callback(hook.shutdown)
    plain = {k: v for k, v in base.items() if not k.startswith(("PG_GQL_JWT", "PG_GQL_UNAUTHORIZED"))}
    plain["PG_GQL_AUTH_HOOK"] = f"http://127.0.0.1:{hook.server_port}/auth"
    for mode in ("GET", "POST"):
        chosen = replay.free_port()
        process = subprocess.Popen([str(ROOT / "zig-out/bin/pg-gql-server")], stdout=subprocess.DEVNULL,
                                   stderr=subprocess.DEVNULL,
                                   env=dict(plain, PG_GQL_LISTEN_PORT=chosen, PG_GQL_AUTH_HOOK_MODE=mode))
        scope.callback(process.wait, timeout=10)
        scope.callback(process.terminate)
        url = f"http://127.0.0.1:{chosen}"
        replay.wait(lambda: process.poll() is None and replay.http_ok(url + "/readyz"), mode + " hook startup")

        def post(headers):
            return request(url + "/v1/graphql", headers, {"query": QUERY})

        def caller(name, **extra):
            return {"Authorization": "Bearer " + name, **extra}

        assert ids(post(caller("u2"))) == [2], mode
        assert ids(post({"x-hasura-admin-secret": secret})) == [1, 2, 3]
        # A caller cannot add to what the hook says.
        assert ids(post(caller("u2", **{"x-hasura-user-id": "u1"}))) == [2]
        for name, status in (("unknown", 401), ("admin", 401), ("nobody", 403), ("broken", 503)):
            found = post(caller(name))
            assert found[0] == status and "data" not in found[1], (mode, name, found)
        assert post({})[0] == 401
        assert post(caller("u2", **{"x-hasura-admin-secret": "wrong"}))[0] in (401, 403)
        started = time.monotonic()
        assert post(caller("slow"))[0] == 503
        assert time.monotonic() - started < 7, "the hook deadline"
        assert ids(post(caller("u2"))) == [2], "serves after a timeout"


def main():
    password, current, previous = secrets.token_hex(32), secrets.token_hex(32), secrets.token_hex(32)
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        db = replay.docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                           "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(replay.docker, "rm", "-f", "-v", db)
        replay.wait(lambda: subprocess.run(
            ["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0,
            "database startup")
        subprocess.run(["docker", "exec", "-i", db, "psql", "-q", "-v", "ON_ERROR_STOP=1", "-U", "pggql"],
                       input=SEED, text=True, check=True, stdout=subprocess.DEVNULL)
        replay.bind("pggql", "127.0.0.1", replay.port(db, 5432), "pggql", password)

        rsa, ec, later = (Signer(directory, "r1", "RS256"), Signer(directory, "e1", "ES256"),
                          Signer(directory, "r2", "RS256"))
        published = Path(directory) / "published"
        published.mkdir()

        def publish(*signers):
            (published / "jwks.json").write_text(json.dumps({"keys": [s.jwk for s in signers]}))

        publish(rsa, ec)
        handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=str(published))
        handler.func.log_message = lambda *args: None
        provider = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=provider.serve_forever, daemon=True).start()

        metadata = Path(directory) / "metadata.json"
        metadata.write_text(json.dumps(METADATA))
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        base = dict(clean, PG_GQL_DB_PORT=replay.port(db, 5432), PG_GQL_DB_PASSWORD=password,
                    PG_GQL_DB_NAME="pggql", PG_GQL_METADATA_FILE=str(metadata), PG_GQL_LISTEN_HOST="127.0.0.1",
                    PG_GQL_ADMIN_SECRETS=f"{current},{previous}", PG_GQL_JWT_ISSUER=ISSUER,
                    PG_GQL_JWT_AUDIENCE=AUDIENCE,
                    PG_GQL_JWT_JWKS_URL=f"http://127.0.0.1:{provider.server_port}/jwks.json",
                    PG_GQL_JWT_JWKS_REFRESH_SECONDS="1", PG_GQL_UNAUTHORIZED_ROLE="guest")

        # A configuration that could let the wrong caller in does not start.
        for changed, error in (
                ({"PG_GQL_JWT_HS256_KEY": "x" * 32}, "InvalidJwtConfiguration"),
                ({"PG_GQL_JWT_JWKS_URL": "http://example.test/jwks.json"}, "InsecureJwkSetUrl"),
                ({"PG_GQL_ADMIN_SECRET": current}, "ConflictingAdminSecrets")):
            refused = subprocess.run([str(ROOT / "zig-out/bin/pg-gql-server")], capture_output=True, text=True,
                                     timeout=60, env=dict(base, PG_GQL_LISTEN_PORT=replay.free_port(), **changed))
            assert refused.returncode != 0 and error in refused.stderr, (error, refused.stderr[-600:])

        chosen = replay.free_port()
        log = open(Path(directory) / "server.log", "w")
        scope.callback(log.close)
        process = subprocess.Popen([str(ROOT / "zig-out/bin/pg-gql-server")],
                                   env=dict(base, PG_GQL_LISTEN_PORT=chosen), stdout=subprocess.DEVNULL, stderr=log)
        scope.callback(process.wait, timeout=10)
        scope.callback(process.terminate)
        url = f"http://127.0.0.1:{chosen}"
        replay.wait(lambda: process.poll() is None and replay.http_ok(url + "/readyz"), "pg-gql startup")
        graphql = url + "/v1/graphql"

        def post(headers):
            return request(graphql, headers, {"query": QUERY})

        def get(headers):
            return request(graphql + "?query=" + urllib.parse.quote(QUERY), headers)

        def bearer(token, **extra):
            return {"Authorization": "Bearer " + token, **extra}

        for transport in (post, get):
            for secret in (current, previous):
                assert ids(transport({"x-hasura-admin-secret": secret})) == [1, 2, 3]
            assert transport({"x-hasura-admin-secret": secrets.token_hex(32)})[0] == 401
            assert ids(transport({})) == [3], "anonymous"
            for signer in (rsa, ec):
                assert ids(transport(bearer(signer.token()))) == [1], signer.algorithm

        forged = {
            "wrong audience": rsa.token(aud="someone-else"),
            "wrong issuer": rsa.token(iss="https://other.test"),
            "expired": rsa.token(exp=int(time.time()) - 1),
            "not yet valid": rsa.token(nbf=int(time.time()) + 300),
            "unknown key": later.token(),
            "another key's name": rsa.token(header={"kid": "e1"}),
            "no signature": rsa.token(header={"alg": "none"}, signature=b""),
            # The public key used as a shared secret.
            "shared-secret confusion": rsa.token(header={"alg": "HS256"}, signature=b"0" * 32),
            "tampered": rsa.token()[:-4] + "AAAA",
        }
        for name, token in forged.items():
            status, body = post(bearer(token))
            assert status == 401 and "data" not in body, (name, status, body)

        # Conflicting credentials are refused, not ranked.
        for headers in (bearer(rsa.token(), **{"x-hasura-admin-secret": current}),
                        bearer(rsa.token(), **{"x-hasura-admin-secret": "wrong"}),
                        {"x-hasura-role": "user"}, {"Authorization": "Basic abc"}):
            assert post(headers)[0] in (401, 403), headers
        assert post(bearer(rsa.token(), **{"x-hasura-role": "admin"}))[0] == 403
        assert post(bearer(rsa.token(), **{"x-hasura-role": "guest"}))[0] == 403

        # Backend-only writes take the admin secret; a token cannot ask for them.
        write = {"query": "mutation { insert_item(objects: []) { affected_rows } }"}
        asked = {"x-hasura-use-backend-only-permissions": "true"}
        claims = {"x-hasura-default-role": "worker", "x-hasura-allowed-roles": ["worker"]}
        for headers in ({"x-hasura-admin-secret": current, "x-hasura-role": "worker"},
                        bearer(rsa.token(**{"https://hasura.io/jwt/claims": claims}), **asked),
                        {"x-hasura-role": "worker", **asked}):
            status, body = request(graphql, headers, write)
            assert "data" not in body, (headers.keys(), status, body)
        status, body = request(graphql, {"x-hasura-admin-secret": current, "x-hasura-role": "worker", **asked}, write)
        assert status == 200 and body["data"]["insert_item"]["affected_rows"] == 0, (status, body)

        # The provider rotates: the new key works and the old one stops.
        publish(later, ec)
        replay.wait(lambda: post(bearer(later.token()))[0] == 200, "key rotation")
        assert post(bearer(rsa.token()))[0] == 401
        # An unreachable or broken provider leaves the last keys in place.
        (published / "jwks.json").write_text("not json")
        time.sleep(2.5)
        assert ids(post(bearer(later.token()))) == [1]
        provider.shutdown()
        time.sleep(1.5)
        assert ids(post(bearer(ec.token()))) == [1]

        hooked(scope, Path(directory), base, current)
    print("authentication passed")


if __name__ == "__main__":
    main()
