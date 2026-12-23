"""One sign-in at a hosted provider you already have (Okta, Entra ID, Auth0 and
others), against this server. Optional, and not in CI: it needs an account. The
suites themselves sign in at Keycloak, Dex and authentik.

    zig build && LIVE_ISSUER=https://<your provider>/ LIVE_AUDIENCE=... \\
      LIVE_CLIENT_ID=... python3 test/http/live_provider.py

With LIVE_USERNAME and LIVE_PASSWORD a person signs in (password grant), else the
application itself does (client credentials). LIVE_CLIENT_SECRET when the
application has one. LIVE_AUDIENCE_CLAIM when it is not `aud`, LIVE_SCOPE for a
provider that wants one. No role is needed in the token: `sub` names the owner.
"""
import base64
import contextlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
for place in ("test", "test/replay", "test/http"):
    sys.path.insert(0, str(ROOT / place))
from bind import bind  # noqa: E402
from providers_e2e import METADATA, QUERY, bearer, call  # noqa: E402
import replay  # noqa: E402

CLAIMS = {"map": {"x-hasura-allowed-roles": ["user"], "x-hasura-default-role": "user", "x-hasura-user-id": {"path": "$.sub"}}}


def token_of(issuer, audience):
    status, found = call(issuer.rstrip("/") + "/.well-known/openid-configuration")
    assert status == 200 and found["issuer"] == issuer, f"the provider calls itself {found.get('issuer') if status == 200 else status}"
    wanted = {"client_id": os.environ["LIVE_CLIENT_ID"], "client_secret": os.environ.get("LIVE_CLIENT_SECRET"),
              "scope": os.environ.get("LIVE_SCOPE"), "audience": audience, "grant_type": "client_credentials"}
    if os.environ.get("LIVE_USERNAME"):
        wanted.update(grant_type="password", username=os.environ["LIVE_USERNAME"], password=os.environ["LIVE_PASSWORD"])
    status, answer = call(found["token_endpoint"], {key: value for key, value in wanted.items() if value})
    # The refusal, never the token.
    assert status == 200, (status, answer)
    return answer["access_token"]


def main():
    missing = [name for name in ("LIVE_ISSUER", "LIVE_AUDIENCE", "LIVE_CLIENT_ID") if not os.environ.get(name)]
    if missing:
        sys.exit(f"set {', '.join(missing)}\n{__doc__}")
    issuer, audience = os.environ["LIVE_ISSUER"], os.environ["LIVE_AUDIENCE"]
    token = token_of(issuer, audience)
    assert token.count(".") == 2, "the access token is opaque, not a JWT: name an API as the audience, if the provider has them"
    claims = token.split(".")[1]
    subject = json.loads(base64.urlsafe_b64decode(claims + "=" * (-len(claims) % 4)))["sub"]

    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        password = secrets.token_hex(16)
        db = replay.docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                           "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(replay.docker, "rm", "-f", "-v", db)
        psql = ["docker", "exec", "-i", db, "psql", "-qAt", "-v", "ON_ERROR_STOP=1", "-h", "127.0.0.1", "-U", "pggql"]
        replay.wait(lambda: subprocess.run([*psql, "-c", "SELECT 1"], capture_output=True).returncode == 0, "database")
        subprocess.run([*psql, "-v", "subject=" + subject], text=True, check=True, timeout=30, input="""
            CREATE TABLE note (id int PRIMARY KEY, owner text NOT NULL);
            INSERT INTO note VALUES (1, :'subject'), (2, 'someone else');""")
        bind("pggql", "127.0.0.1", replay.port(db, 5432), "pggql", password)
        metadata = Path(directory) / "metadata.json"
        metadata.write_text(json.dumps(METADATA))
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_", "LIVE_"))}

        def serve(audience):
            listen = str(replay.free_port())
            log = (Path(directory) / f"{listen}.log").open("w+")
            scope.callback(log.close)
            process = subprocess.Popen([ROOT / "zig-out/bin/pg-gql-server"], stdout=log, stderr=log, env=dict(
                clean, PG_GQL_DB_HOST="127.0.0.1", PG_GQL_DB_PORT=str(replay.port(db, 5432)), PG_GQL_DB_USER="pggql",
                PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="pggql", PG_GQL_ADMIN_SECRET=secrets.token_hex(32),
                PG_GQL_METADATA_FILE=str(metadata), PG_GQL_LISTEN_PORT=listen, PG_GQL_JWT_ISSUER=issuer,
                PG_GQL_JWT_AUDIENCE=audience, PG_GQL_JWT_CLAIMS=json.dumps(CLAIMS),
                PG_GQL_JWT_AUDIENCE_CLAIM=os.environ.get("LIVE_AUDIENCE_CLAIM") or "aud"))
            scope.callback(process.wait, timeout=30)
            scope.callback(process.terminate)

            def up():
                assert process.poll() is None, Path(log.name).read_text()[-1500:]
                return replay.http_ok(f"http://127.0.0.1:{listen}/healthz")

            replay.wait(up, "server")
            return lambda sent: call(f"http://127.0.0.1:{listen}/v1/graphql", QUERY, bearer(sent) if sent else {})

        ask = serve(audience)
        status, body = ask(token)
        assert (status, body) == (200, {"data": {"note": [{"id": 1}]}}), (status, body)
        signed, _, signature = token.rpartition(".")
        assert ask(f"{signed}.{'B' if signature[0] == 'A' else 'A'}{signature[1:]}")[0] == 401, "a changed signature"
        assert ask(None)[0] == 401, "no token"
        assert serve(audience + "-other")(token)[0] == 401, "a token for another audience"
    print("live provider passed")


if __name__ == "__main__":
    main()
