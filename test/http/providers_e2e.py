"""People sign in at real identity providers and use the API (B1): Keycloak and
Dex, each configured by its issuer alone, and both at once. Keycloak runs the
realm of examples/auth, then changes its signing key and algorithm under a
running server.

    zig build && python3 test/http/providers_e2e.py

Keycloak is its own release from Maven Central, kept in zig-out/keycloak, and
needs Java 21.
"""
import base64
import contextlib
import hashlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
for place in ("test", "test/replay"):
    sys.path.insert(0, str(ROOT / place))
from bind import bind  # noqa: E402
import replay  # noqa: E402

VERSION, DIGEST = "26.8.4", "2668ac3b86df262d3ee1356ab90610606d2648ef7f0cce7b718d62be52e9f9cd"
RELEASE = f"org/keycloak/keycloak-quarkus-dist/{VERSION}/keycloak-quarkus-dist-{VERSION}.tar.gz"
# Either may turn a shared build machine away for a while. The digest is what is trusted.
MAVEN = ["https://repo1.maven.org/maven2/", "https://maven-central.storage-download.googleapis.com/maven2/"]
DEX = "dexidp/dex@sha256:65b72ca0f4b0bf6d4ada84ec21da8851782563404ac7b8f926923d27ceced9ab"
# Of "alice", which Dex takes in place of the password.
BCRYPT = "$2b$10$Rok/HMWmU0wXnMpA/f35VOWmMim8FgcTdtUwbBg1Gpfi.v2thOTPq"
ORIGIN = "http://localhost:5173/"
SEED = """
CREATE TABLE note (id int PRIMARY KEY, owner text NOT NULL);
INSERT INTO note VALUES (1, 'alice@example.org'), (2, 'bob@example.org');
"""
METADATA = {"version": 1, "tables": ["note"], "roles": [
    {"name": "user", "select": [{"collection": "note", "columns": ["id"],
                                 "predicate": {"owner": {"_eq": {"session": "x-hasura-user-id"}}}}]},
    {"name": "editor", "select": [{"collection": "note", "columns": ["id"], "predicate": {}}]}]}
QUERY = {"query": "{ note(order_by: {id: asc}) { id } }"}
EMAIL = {"path": "$.email"}
ROLES = {"map": {"x-hasura-allowed-roles": {"path": "$.realm_access.roles"}, "x-hasura-default-role": "user",
                 "x-hasura-user-id": EMAIL}}
EVERYONE = {"map": {"x-hasura-allowed-roles": ["user"], "x-hasura-default-role": "user", "x-hasura-user-id": EMAIL}}


def call(url, body=None, headers=None, method=None):
    form = isinstance(body, dict) and "grant_type" in body
    data = None if body is None else urllib.parse.urlencode(body).encode() if form else json.dumps(body).encode()
    kind = "application/x-www-form-urlencoded" if form else "application/json"
    request = urllib.request.Request(url, data, {"content-type": kind, **(headers or {})}, method=method)
    try:
        with urllib.request.urlopen(request, timeout=30) as answer:
            text = answer.read()
            return answer.status, json.loads(text) if text else None
    except urllib.error.HTTPError as refused:
        with refused:
            text = refused.read().decode()
            with contextlib.suppress(ValueError):
                text = json.loads(text)
            return refused.code, text


def bearer(token, **more):
    return {"authorization": "Bearer " + token, **more}


def keycloak_home(directory):
    kept = ROOT / "zig-out/keycloak" / RELEASE.rsplit("/", 1)[1]
    if not kept.exists():
        kept.parent.mkdir(parents=True, exist_ok=True)
        part = kept.with_suffix(".part")
        for attempt in range(6):
            try:
                urllib.request.urlretrieve(MAVEN[attempt % 2] + RELEASE, part)
                break
            except OSError as error:
                print(f"{MAVEN[attempt % 2]}: {error}", flush=True)
                if attempt == 5:
                    raise
                time.sleep(5 * attempt)
        part.rename(kept)
    assert hashlib.sha256(kept.read_bytes()).hexdigest() == DIGEST, f"{kept} is not Keycloak {VERSION}"
    with tarfile.open(kept) as archive:
        archive.extractall(directory, filter="data")
    return directory / f"keycloak-{VERSION}"


class Keycloak:
    def __init__(self, scope, directory):
        self.base = f"http://127.0.0.1:{replay.free_port()}"
        self.issuer, self.word = self.base + "/realms/app", secrets.token_hex(16)
        home = keycloak_home(directory)
        (home / "data/import").mkdir(parents=True)
        (home / "data/import/realm.json").write_text((ROOT / "examples/auth/realm.json").read_text())
        environment = dict(os.environ, KC_BOOTSTRAP_ADMIN_USERNAME="root", KC_BOOTSTRAP_ADMIN_PASSWORD=self.word)
        if "JAVA_HOME_21_X64" in os.environ:
            environment["JAVA_HOME"] = os.environ["JAVA_HOME_21_X64"]
        self.log = directory / "keycloak.log"
        with self.log.open("w") as log:
            self.process = subprocess.Popen(
                [home / "bin/kc.sh", "start-dev", "--import-realm", "--db=dev-mem", "--http-host=127.0.0.1",
                 "--http-port=" + self.base.rsplit(":", 1)[1]], stdout=log, stderr=log, env=environment)
        scope.callback(self.stop)

    def stop(self):
        self.process.terminate()
        self.process.wait(timeout=30)

    def ready(self):
        try:
            replay.wait(lambda: replay.http_ok(self.issuer + "/.well-known/openid-configuration"), "Keycloak")
        except RuntimeError:
            raise RuntimeError(self.log.read_text()[-3000:])

    def sign_in(self, name, client="app", realm="app", word=None):
        status, answer = call(f"{self.base}/realms/{realm}/protocol/openid-connect/token",
                              {"grant_type": "password", "client_id": client, "username": name, "password": word or name,
                               "scope": "openid email"})
        assert status == 200, (name, status, answer)
        return answer["access_token"]

    def manage(self, path, body=None, method=None):
        token = self.sign_in("root", "admin-cli", "master", self.word)
        status, answer = call(f"{self.base}/admin/realms/{path}", body, bearer(token), method)
        assert status < 300, (path, status, answer)
        return answer


def algorithm(token):
    head = token.split(".")[0]
    return json.loads(base64.urlsafe_b64decode(head + "=" * (-len(head) % 4)))["alg"]


def main():
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        directory.chmod(0o755)
        keycloak = Keycloak(scope, directory)
        password, secret = secrets.token_hex(16), secrets.token_hex(32)
        db = replay.docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                           "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(replay.docker, "rm", "-f", "-v", db)

        port, client_secret = replay.free_port(), secrets.token_hex(16)
        dex_issuer = f"http://127.0.0.1:{port}/dex"
        (directory / "dex.yaml").write_text(json.dumps({
            "issuer": dex_issuer, "storage": {"type": "memory"}, "web": {"http": "0.0.0.0:5556"},
            "oauth2": {"passwordConnector": "local"}, "enablePasswordDB": True,
            "staticClients": [{"id": "web", "name": "web", "secret": client_secret, "redirectURIs": ["http://127.0.0.1/"]}],
            "staticPasswords": [{"email": "alice@example.org", "username": "alice", "userID": "1",
                                 "hash": BCRYPT}]}))
        (directory / "dex.yaml").chmod(0o644)
        dex = replay.docker("run", "-d", "-p", f"127.0.0.1:{port}:5556", "-v", f"{directory}/dex.yaml:/etc/dex/config.yaml:ro",
                            DEX, "dex", "serve", "/etc/dex/config.yaml")
        scope.callback(replay.docker, "rm", "-f", "-v", dex)

        command = ["docker", "exec", "-i", db, "psql", "-qAt", "-v", "ON_ERROR_STOP=1", "-h", "127.0.0.1", "-U", "pggql"]
        replay.wait(lambda: subprocess.run([*command, "-c", "SELECT 1"], capture_output=True).returncode == 0, "database")
        subprocess.run(command, input=SEED, text=True, check=True, timeout=30)
        bind("pggql", "127.0.0.1", replay.port(db, 5432), "pggql", password)
        (directory / "metadata.json").write_text(json.dumps(METADATA))
        replay.wait(lambda: replay.http_ok(dex_issuer + "/.well-known/openid-configuration"), "Dex")
        keycloak.ready()

        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        environment = dict(clean, PG_GQL_DB_HOST="127.0.0.1", PG_GQL_DB_PORT=str(replay.port(db, 5432)), PG_GQL_DB_USER="pggql",
                           PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="pggql", PG_GQL_ADMIN_SECRET=secret,
                           PG_GQL_METADATA_FILE=str(directory / "metadata.json"))

        def serve(**settings):
            listen, manage = str(replay.free_port()), str(replay.free_port())
            log = (directory / f"server-{listen}.log").open("w+")
            scope.callback(log.close)
            process = subprocess.Popen([ROOT / "zig-out/bin/pg-gql-server"], stdout=log, stderr=log, env=dict(
                environment, PG_GQL_LISTEN_PORT=listen, PG_GQL_MANAGEMENT_PORT=manage, **settings))
            scope.callback(process.wait, timeout=30)
            scope.callback(process.kill)

            def up():
                assert process.poll() is None, Path(log.name).read_text()[-1500:]
                return replay.http_ok(f"http://127.0.0.1:{listen}/healthz")

            replay.wait(up, "server")

            def ask(token=None, role=None):
                headers = {**(bearer(token) if token else {}), **({"x-hasura-role": role} if role else {})}
                status, body = call(f"http://127.0.0.1:{listen}/v1/graphql", QUERY, headers)
                if status == 200 and "errors" not in body:
                    return [row["id"] for row in body["data"]["note"]]
                assert "data" not in body, body
                return status

            return ask, f"http://127.0.0.1:{manage}"

        def refused_start(reason, **settings):
            done = subprocess.run([ROOT / "zig-out/bin/pg-gql-server"], capture_output=True, text=True, timeout=30, env=dict(
                environment, PG_GQL_LISTEN_PORT=str(replay.free_port()), **settings))
            assert done.returncode == 1 and reason in done.stderr, (reason, done.returncode, done.stderr[-800:])

        def spoiled(token):
            signed, _, signature = token.rpartition(".")
            return f"{signed}.{'B' if signature[0] == 'A' else 'A'}{signature[1:]}"

        # One provider, by issuer and audience: its keys are found, its roles used.
        only = dict(PG_GQL_JWT_ISSUER=keycloak.issuer, PG_GQL_JWT_AUDIENCE="app", PG_GQL_JWT_CLAIMS=json.dumps(ROLES))
        operators = dict(PG_GQL_OPERATOR_JWT_ISSUER=keycloak.issuer, PG_GQL_OPERATOR_JWT_AUDIENCE="console",
                         PG_GQL_OPERATOR_NAME_CLAIM="email", PG_GQL_OPERATOR_GROUP_SCOPES="operator=read")
        ask, management = serve(**only, **operators)
        alice, bob = keycloak.sign_in("alice"), keycloak.sign_in("bob")
        assert (ask(alice), ask(bob)) == ([1], [2])
        assert ask(alice, "editor") == [1, 2]
        for what, answer in {"a role not held": ask(bob, "editor"), "administration": ask(alice, "admin"),
                             "no roles": ask(keycloak.sign_in("carol")), "no token": ask(), "a changed signature": ask(spoiled(alice)),
                             "another application's token": ask(keycloak.sign_in("alice", "other")),
                             "another realm's token": ask(keycloak.sign_in("root", "admin-cli", "master", keycloak.word))}.items():
            assert answer in (401, 403), (what, answer)

        # The console's sign-in, with the operator's keys found the same way.
        def console(name):
            done = subprocess.run(
                ["node", "--experimental-strip-types", str(ROOT / "test/operations/console_signin.mjs")], capture_output=True,
                text=True, timeout=60, env=dict(clean, ISSUER=keycloak.issuer, CLIENT="console", REDIRECT=ORIGIN,
                                                SCOPE="openid email", EMAIL=name, PASSWORD=name))
            assert done.returncode == 0, done.stderr[-1500:]
            return json.loads(done.stdout)

        session = console("alice")
        assert session["name"] == "alice@example.org"
        assert call(management + "/revision", headers=bearer(session["token"]))[0] == 200
        assert call(management + "/revision", headers=bearer(console("bob")["token"]))[0] == 403
        assert call(management + "/revision", headers=bearer(alice))[0] == 401

        # Keycloak names the application in `azp` whether or not it is an audience.
        by_client, _ = serve(**{**only, "PG_GQL_JWT_AUDIENCE": "other"}, PG_GQL_JWT_AUDIENCE_CLAIM="azp")
        assert by_client(keycloak.sign_in("alice", "other")) == [1]
        assert by_client(alice) == 401

        # Two providers at once, each with its own keys, audience and layout.
        both, _ = serve(PG_GQL_JWT_PROVIDERS=json.dumps([
            {"issuer": keycloak.issuer, "audience": "app", "claims": ROLES},
            {"issuer": dex_issuer, "audience": "web", "claims": EVERYONE}]))
        basic = base64.b64encode(f"web:{client_secret}".encode()).decode()
        status, answer = call(dex_issuer + "/token", {"grant_type": "password", "scope": "openid email",
                                                      "username": "alice@example.org", "password": "alice"},
                              {"authorization": "Basic " + basic})
        assert status == 200, (status, answer)
        assert (both(answer["id_token"]), both(alice), both(bob)) == ([1], [1], [2])
        assert both(answer["id_token"], "editor") in (401, 403)
        assert ask(answer["id_token"]) == 401

        # The provider changes keys at once, without publishing them first, and
        # signs with every algorithm it has. The refresh is a minute away, once the
        # one the tokens above asked for is over.
        time.sleep(6)
        for kind, config in (*(("rsa-generated", {"algorithm": [name]}) for name in ("RS256", "RS384", "RS512", "PS256", "PS384", "PS512")),
                             *(("ecdsa-generated", {"ecdsaEllipticCurveKey": [name]}) for name in ("P-256", "P-384", "P-521")),
                             ("eddsa-generated", {"eddsaEllipticCurveKey": ["Ed25519"]})):
            keycloak.manage("app/components", {"name": f"{kind} {config}", "providerId": kind,
                                               "providerType": "org.keycloak.keys.KeyProvider",
                                               "config": {**config, "priority": ["200"]}})
        rotated = keycloak.sign_in("alice")
        began = time.monotonic()
        assert ask(rotated) == 401
        replay.wait(lambda: ask(rotated) == [1], "the new key")
        assert time.monotonic() - began < 15
        for name in ("RS256", "RS384", "RS512", "PS256", "PS384", "PS512", "ES256", "ES384", "EdDSA"):
            keycloak.manage("app", {"defaultSignatureAlgorithm": name}, "PUT")
            token = keycloak.sign_in("alice")
            assert algorithm(token) == name, (name, algorithm(token))
            assert ask(token) == [1], name
            assert ask(spoiled(token)) == 401, name
        # A curve this server does not know is refused, and its key stops nothing else.
        keycloak.manage("app", {"defaultSignatureAlgorithm": "ES512"}, "PUT")
        assert ask(keycloak.sign_in("alice")) == 401
        assert ask(alice) == [1]

        # Mistakes stop the start and say why.
        refused_start("IssuerMismatch", **{**only, "PG_GQL_JWT_ISSUER": keycloak.issuer + "/"})
        refused_start("JwkSetUnavailable", **{**only, "PG_GQL_JWT_ISSUER": keycloak.base + "/realms/absent"})
        refused_start("InsecureJwkSetUrl", **{**only, "PG_GQL_JWT_ISSUER": "http://idp.example"})

        # The provider is gone: tokens it issued still work, a new server does not start.
        keycloak.stop()
        assert (ask(alice), both(answer["id_token"])) == ([1], [1])
        refused_start("no signing keys from " + keycloak.issuer, **only)
    print("identity providers passed")


if __name__ == "__main__":
    main()
