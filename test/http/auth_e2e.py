"""Authentication across transports (G3.08): rotating admin secrets, anonymous
access, and RS256/ES256 tokens whose JWK set rotates under a running server.

    zig build && python3 test/http/auth_e2e.py
"""
import base64
import contextlib
import functools
import hashlib
import hmac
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
METADATA = {"version": 1, "tables": ["item"], "pages": ["item"], "roles": [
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
        payload = {claim: value for claim, value in payload.items() if value is not None}
        head = {"alg": self.algorithm, "kid": self.kid, "typ": "JWT", **(header or {})}
        signed = f"{b64(json.dumps(head).encode())}.{b64(json.dumps(payload).encode())}"
        return f"{signed}.{b64(self.sign(signed.encode()) if signature is None else signature)}"


class Shared(Signer):
    def __init__(self, kid, key):
        self.kid, self.key, self.algorithm = kid, key, "HS256"

    def sign(self, message):
        return hmac.new(self.key.encode(), message, hashlib.sha256).digest()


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


def says(response, status, code, message):
    """A refusal in v2's words and code, which its clients act on. The status is ours."""
    assert response == (status, {"errors": [{"message": message, "extensions": {"path": "$", "code": code}}]}), response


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


HASURA = "https://hasura.io/jwt/claims"


def laid_out(scope, directory, base, signer, operator):
    """A provider that puts the claims elsewhere (PG_GQL_JWT_CLAIMS), as v2's
    claims_namespace, claims_namespace_path, claims_format and claims_map do."""
    session = {"x-hasura-default-role": "user", "x-hasura-allowed-roles": ["user"], "x-hasura-user-id": "u1"}
    server = str(ROOT / "zig-out/bin/pg-gql-server")

    for wrong in ('{"path": "claims"}', '{"path": "$.a..b"}', '{"path": "$", "namespace": "x"}', '{"pth": "$"}', "{}",
                  '{"map": {"x-hasura-default-role": "user"}}',
                  '{"map": {"x-hasura-allowed-roles": ["user"], "x-hasura-default-role": "user", "sub": {"path": "$.sub"}}}',
                  '{"map": {"x-hasura-allowed-roles": ["user"], "x-hasura-default-role": "user"}, "format": "stringified_json"}'):
        refused = subprocess.run([server], capture_output=True, text=True, timeout=60,
                                 env=dict(base, PG_GQL_LISTEN_PORT=replay.free_port(), PG_GQL_JWT_CLAIMS=wrong))
        assert refused.returncode != 0 and "InvalidClaimsConfiguration" in refused.stderr, (wrong, refused.stderr[-600:])

    @contextlib.contextmanager
    def serving(claims):
        chosen = replay.free_port()
        with (directory / "claims.log").open("w") as log:
            process = subprocess.Popen([server], stdout=subprocess.DEVNULL, stderr=log, env=dict(
                base, PG_GQL_LISTEN_PORT=chosen, PG_GQL_JWT_CLAIMS=json.dumps(claims)))
            try:
                url = f"http://127.0.0.1:{chosen}"
                replay.wait(lambda: process.poll() is None and replay.http_ok(url + "/readyz"), "pg-gql startup")

                def ask(token, **extra):
                    return request(url + "/v1/graphql", {"Authorization": "Bearer " + token, **extra}, {"query": QUERY})

                yield ask
            finally:
                process.terminate()
                process.wait(timeout=10)

    def refused(answer):
        status, body = answer
        # A token refused at the door, or a rule left without the variable it needs.
        denied = status == 200 and body["errors"][0]["extensions"]["code"] == "access-denied"
        assert (status in (401, 403) or denied) and "data" not in body, answer

    # Under one key of the provider's choosing; the usual one then means nothing.
    with serving({"namespace": "https://idp.test/claims"}) as ask:
        assert ids(ask(signer.token(**{"https://idp.test/claims": session, HASURA: None}))) == [1]
        refused(ask(signer.token()))
    with serving({"path": "$.app['claims'].list[0]"}) as ask:
        assert ids(ask(signer.token(app={"claims": {"list": [session]}}))) == [1]
        refused(ask(signer.token()))
        refused(ask(signer.token(app={"claims": {"list": []}})))
    with serving({"namespace": HASURA, "format": "stringified_json"}) as ask:
        assert ids(ask(signer.token(**{HASURA: json.dumps(session)}))) == [1]
        refused(ask(signer.token()))
        refused(ask(signer.token(**{HASURA: "not json"})))
    # Claim by claim. Only mapped claims become the session: a block the token
    # also carries under the usual key is not read.
    mapping = {"x-hasura-allowed-roles": {"path": "$['https://idp.test/roles']", "default": ["user"]},
               "x-hasura-default-role": "user", "x-hasura-user-id": {"path": "$.who.id"}}
    with serving({"map": mapping}) as ask:
        other = {**session, "x-hasura-user-id": "u2"}
        assert ids(ask(signer.token(who={"id": "u1"}, **{HASURA: other}))) == [1]
        assert ids(ask(signer.token(who={"id": "u2"}, **{"https://idp.test/roles": ["user"]}))) == [2]
        refused(ask(signer.token()))
        refused(ask(signer.token(who={"id": 1})))
        refused(ask(signer.token(who={"id": "u1"}, **{"https://idp.test/roles": "user"})))
        refused(ask(signer.token(who={"id": "u1"}, **{"https://idp.test/roles": ["other"]})))
        refused(ask(signer.token(who={"id": "u1"}, **{"https://idp.test/roles": ["user", "admin"]}), **{"x-hasura-role": "admin"}))


def several(directory, base, rsa):
    """Two providers, each with its own keys, audience and layout; the token's
    issuer picks which one judges it."""
    other_issuer = "https://second.test"
    shared = Shared("h1", secrets.token_hex(32))
    published = directory / "first.json"
    published.write_text(json.dumps({"keys": [rsa.jwk]}))
    first = {"issuer": ISSUER, "audience": AUDIENCE, "jwks_file": str(published)}
    second = {"issuer": other_issuer, "audience": "second", "hs256_key": shared.key,
              "claims": {"namespace": "claims"}}
    server = str(ROOT / "zig-out/bin/pg-gql-server")
    env = {k: v for k, v in base.items() if not k.startswith("PG_GQL_JWT")}

    for providers, extra in (([first, {**second, "issuer": ISSUER}], {}), ([], {}), ([{**first, "jwks_url": "https://x.test"}], {}),
                             ([{**second, "hs256_key": "short"}], {}), ([{**first, "audiences": "a"}], {}),
                             ([first], {"PG_GQL_JWT_ISSUER": ISSUER})):
        refused = subprocess.run([server], capture_output=True, text=True, timeout=60, env=dict(
            env, PG_GQL_LISTEN_PORT=replay.free_port(), PG_GQL_JWT_PROVIDERS=json.dumps(providers), **extra))
        assert refused.returncode != 0 and "InvalidJwtConfiguration" in refused.stderr, (providers, refused.stderr[-600:])
        assert shared.key not in refused.stderr

    chosen = replay.free_port()
    with (directory / "providers.log").open("w") as log:
        process = subprocess.Popen([server], stdout=subprocess.DEVNULL, stderr=log, env=dict(
            env, PG_GQL_LISTEN_PORT=chosen, PG_GQL_JWT_PROVIDERS=json.dumps([first, second])))
        try:
            url = f"http://127.0.0.1:{chosen}"
            replay.wait(lambda: process.poll() is None and replay.http_ok(url + "/readyz"), "pg-gql startup")

            def ask(token):
                return request(url + "/v1/graphql", {"Authorization": "Bearer " + token}, {"query": QUERY})

            claims = {"x-hasura-default-role": "user", "x-hasura-allowed-roles": ["user"], "x-hasura-user-id": "u2"}
            theirs = {"iss": other_issuer, "aud": "second", "claims": claims}
            assert ids(ask(rsa.token())) == [1]
            assert ids(ask(shared.token(**theirs))) == [2]
            for name, token in {
                    "the second provider signing as the first": shared.token(),
                    "the first signing as the second": rsa.token(**theirs),
                    "the first's audience at the second": shared.token(**{**theirs, "aud": AUDIENCE}),
                    "an issuer nobody configured": rsa.token(iss="https://third.test")}.items():
                status, body = ask(token)
                assert status == 401 and "data" not in body, (name, status, body)
        finally:
            process.terminate()
            process.wait(timeout=10)


def carried(directory, base, rsa, secret):
    """A token in a cookie or another header, as v2's `header`, and `allowed_skew`."""
    other_issuer = "https://second.test"
    shared = Shared("h1", secrets.token_hex(32))
    published = directory / "carried.json"
    published.write_text(json.dumps({"keys": [rsa.jwk]}))
    first = {"issuer": ISSUER, "audience": AUDIENCE, "jwks_file": str(published)}
    second = {"issuer": other_issuer, "audience": "second", "hs256_key": shared.key}
    server = str(ROOT / "zig-out/bin/pg-gql-server")
    env = {k: v for k, v in base.items() if not k.startswith("PG_GQL_JWT")}
    origin = "https://app.example.com"
    env["PG_GQL_CORS_ORIGINS"] = origin

    for wrong in ({"header": {"type": "Query", "name": "t"}}, {"header": {"type": "Cookie"}},
                  {"header": {"type": "Authorization", "name": "x"}}, {"header": {"type": "Cookie", "name": "a;b"}},
                  {"header": {"type": "CustomHeader", "name": "Authorization"}},
                  {"header": {"type": "CustomHeader", "name": "X-Hasura-Admin-Secret"}}, {"allowed_skew": 601}):
        refused = subprocess.run([server], capture_output=True, text=True, timeout=60, env=dict(
            env, PG_GQL_LISTEN_PORT=replay.free_port(), PG_GQL_JWT_PROVIDERS=json.dumps([{**first, **wrong}])))
        assert refused.returncode != 0 and "InvalidJwtConfiguration" in refused.stderr, (wrong, refused.stderr[-600:])

    @contextlib.contextmanager
    def serving(settings):
        chosen = replay.free_port()
        with (directory / "carried.log").open("w") as log:
            process = subprocess.Popen([server], stdout=subprocess.DEVNULL, stderr=log,
                                       env=dict(env, PG_GQL_LISTEN_PORT=chosen, **settings))
            try:
                url = f"http://127.0.0.1:{chosen}"
                replay.wait(lambda: process.poll() is None and replay.http_ok(url + "/readyz"), "pg-gql startup")

                def ask(headers, method="POST"):
                    found = url + "/v1/graphql"
                    data = None
                    if method == "POST":
                        data = json.dumps({"query": QUERY}).encode()
                        headers = {"Content-Type": "application/json", **headers}
                    elif method == "GET":
                        found += "?query=" + urllib.parse.quote(QUERY)
                    asked = urllib.request.Request(found, data, headers, method=method)
                    try:
                        with urllib.request.urlopen(asked, timeout=15) as response:
                            body = response.read()
                            return response.status, json.loads(body) if body else None, response.headers
                    except urllib.error.HTTPError as error:
                        with error:
                            return error.code, json.loads(error.read()), error.headers

                yield ask
            finally:
                process.terminate()
                process.wait(timeout=10)

    def seen(answer):
        return ids(answer[:2])

    def refused(answer, *statuses):
        status, body, _ = answer
        assert status in (statuses or (401,)) and "data" not in (body or {}), (status, body)

    # A cookie travels by itself, so it writes or posts only from an allowed origin.
    with serving({"PG_GQL_JWT_PROVIDERS": json.dumps([{**first, "header": {"type": "Cookie", "name": "session"}}])}) as ask:
        token = rsa.token()
        jar = {"Cookie": f"theme=dark; session={token}; other=1"}
        assert seen(ask(jar, "GET")) == [1]
        refused(ask(jar), 403)
        refused(ask({**jar, "Origin": "https://evil.test"}), 403)
        refused(ask({**jar, "Origin": "https://evil.test"}, "GET"), 403)
        answer = ask({**jar, "Origin": origin})
        assert seen(answer) == [1], answer[:2]
        assert answer[2]["access-control-allow-origin"] == origin and answer[2]["access-control-allow-credentials"] == "true"
        status, _, headers = ask({"Origin": origin}, "OPTIONS")
        assert status == 204 and headers["access-control-allow-credentials"] == "true", (status, dict(headers))
        posted = {"Origin": origin}
        refused(ask({**posted, "Cookie": f"session={rsa.token(exp=int(time.time()) - 1)}"}))
        refused(ask({**posted, "Cookie": f"session={token}; session={token}"}))
        refused(ask({**posted, **jar, "Authorization": "Bearer " + token}))
        refused(ask({**posted, "Authorization": "Bearer " + token}))
        # No session cookie is no credential; the admin secret outranks one.
        assert seen(ask({**posted, "Cookie": "theme=dark"})) == [3]
        assert seen(ask({**jar, "x-hasura-admin-secret": secret})) == [1, 2, 3]

    with serving({"PG_GQL_JWT_PROVIDERS": json.dumps([{**first, "header": {"type": "CustomHeader", "name": "X-App-Token"}}])}) as ask:
        sent = {"x-app-token": rsa.token()}
        assert seen(ask(sent)) == [1]
        status, _, headers = ask({"Origin": origin}, "OPTIONS")
        assert "x-app-token" in headers["access-control-allow-headers"].lower() and headers["access-control-allow-credentials"] is None
        refused(ask({**sent, "x-hasura-admin-secret": secret}))
        refused(ask({"Authorization": "Bearer " + rsa.token()}))

    # Two providers that look in different places; a request carries one token.
    both = [first, {**second, "header": {"type": "Cookie", "name": "session"}}]
    with serving({"PG_GQL_JWT_PROVIDERS": json.dumps(both)}) as ask:
        claims = {"x-hasura-default-role": "user", "x-hasura-allowed-roles": ["user"], "x-hasura-user-id": "u2"}
        theirs = shared.token(iss=other_issuer, aud="second", **{HASURA: claims})
        bearer = {"Authorization": "Bearer " + rsa.token()}
        assert seen(ask(bearer)) == [1]
        assert seen(ask({"Cookie": f"session={theirs}"}, "GET")) == [2]
        refused(ask({**bearer, "Cookie": f"session={theirs}"}, "GET"))
        refused(ask({"Cookie": f"session={rsa.token()}"}, "GET"))
        refused(ask({"Authorization": "Bearer " + theirs}))

    single = {k: v for k, v in base.items() if k.startswith("PG_GQL_JWT")}
    skewed = {**single, "PG_GQL_JWT_ALLOWED_SKEW_SECONDS": "30", "PG_GQL_JWT_HEADER": '{"type": "Cookie", "name": "t"}'}
    with serving(skewed) as ask:
        def held(**times):
            return ask({"Cookie": "t=" + rsa.token(**times)}, "GET")

        now = int(time.time())
        assert seen(held(exp=now - 5)) == [1] and seen(held(nbf=now + 20)) == [1]
        refused(held(exp=now - 120))
        refused(held(nbf=now + 120))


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
        unauthorized = "Authentication hook unauthorized this request"
        for name, *expected in (("unknown", 401, "access-denied", unauthorized), ("admin", 401, "access-denied", unauthorized),
                                ("nobody", 403, "access-denied", "requested role is unavailable"),
                                ("broken", 503, "unexpected", "Invalid response from authorization hook")):
            says(post(caller(name)), *expected)
        says(post({}), 401, "access-denied", unauthorized)
        says(post({"x-hasura-admin-secret": "wrong"}), 401, "access-denied", 'invalid "x-hasura-admin-secret"')
        says(post(caller("u2", **{"x-hasura-admin-secret": "wrong"})), 401, "invalid-headers", "a request carries one credential")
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
                    PG_GQL_JWT_JWKS_REFRESH_SECONDS="1", PG_GQL_UNAUTHORIZED_ROLE="guest", PG_GQL_CURSOR_KEYS="k" * 40)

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

        now = int(time.time())
        unsigned = "JWSError JWSInvalidSignature"
        forged = {
            "wrong audience": (rsa.token(aud="someone-else"), "JWTNotInAudience"),
            "wrong issuer": (rsa.token(iss="https://other.test"), "JWTNotInIssuer"),
            "expired": (rsa.token(exp=now - 1), "JWTExpired"),
            "expired between two seconds": (rsa.token(exp=now - 0.5), "JWTExpired"),
            "never expiring": (rsa.token(exp=None), "it does not say when it expires"),
            "not yet valid": (rsa.token(nbf=now + 300), "JWTNotYetValid"),
            "unknown key": (later.token(), unsigned),
            "another key's name": (rsa.token(header={"kid": "e1"}), unsigned),
            "no signature": (rsa.token(header={"alg": "none"}, signature=b""), unsigned),
            # The public key used as a shared secret.
            "shared-secret confusion": (rsa.token(header={"alg": "HS256"}, signature=b"0" * 32), unsigned),
            "tampered": (rsa.token()[:-4] + "AAAA", unsigned),
            "no token": ("abc", "it is not a signed token"),
        }
        for name, (token, why) in forged.items():
            says(post(bearer(token)), 401, "invalid-jwt", "Could not verify JWT: " + why)
        assert ids(post(bearer(rsa.token(exp=now + 60.5, nbf=now - 0.5)))) == [1], "times with a fraction"

        # Conflicting credentials are refused, not ranked.
        for wrong in (current, "wrong"):
            says(post(bearer(rsa.token(), **{"x-hasura-admin-secret": wrong})), 401, "invalid-headers", "a request carries one credential")
        says(post({"x-hasura-admin-secret": "wrong"}), 401, "access-denied", 'invalid "x-hasura-admin-secret"')
        says(post({"Authorization": "Basic abc"}), 401, "invalid-headers", "Malformed Authorization header")
        says(post({"x-hasura-role": "user"}), 401, "invalid-headers", "Missing 'Authorization' or 'Cookie' header in JWT authentication mode")
        for role in ("admin", "guest"):
            says(post(bearer(rsa.token(), **{"x-hasura-role": role})), 403, "access-denied", "Your requested role is not in allowed roles")
        # What a token must say of its bearer.
        for block, why in ((None, "the token has no claims where this server looks for them"),
                           ("text", "the token's claims are not of the form this server expects")):
            says(post(bearer(rsa.token(**{HASURA: block}))), 401, "jwt-invalid-claims", why)
        whole = {"x-hasura-default-role": "user", "x-hasura-allowed-roles": ["user"], "x-hasura-user-id": "u1"}
        for name in ("x-hasura-default-role", "x-hasura-allowed-roles"):
            says(post(bearer(rsa.token(**{HASURA: {k: v for k, v in whole.items() if k != name}}))), 401,
                 "jwt-missing-role-claims", f'JWT claim does not contain "{name}"')
        says(post(bearer(rsa.token(**{HASURA: {**whole, "x-hasura-default-role": "absent", "x-hasura-allowed-roles": ["absent"]}}))), 403,
             "access-denied", "requested role is unavailable")
        # A REST caller gets a problem document, and both are told how to sign in.
        for path, kind in (("/api/v1/pages/item?first=1", "application/problem+json"), ("/v1/graphql", "application/json")):
            asked = urllib.request.Request(url + path, None if "pages" in path else b"{}", {"Content-Type": "application/json", **bearer("abc")})
            try:
                urllib.request.urlopen(asked, timeout=15)
                raise AssertionError(path)
            except urllib.error.HTTPError as error:
                with error:
                    found = json.loads(error.read())
                assert (error.code, error.headers["Content-Type"], error.headers["WWW-Authenticate"]) == (401, kind, "Bearer"), (path, found)
                assert found.get("code") == ("unauthenticated" if "pages" in path else None), found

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

        laid_out(scope, Path(directory), base, rsa, current)
        several(Path(directory), base, rsa)
        carried(Path(directory), base, rsa, current)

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
