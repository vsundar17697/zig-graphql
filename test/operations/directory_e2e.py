"""People sign in through a real identity provider over a real directory (G6.05):
Dex in front of OpenLDAP. A directory group grants a scope, a person's name in
the audit is their address, a group taken away stops the next token, and a
provider or directory that is gone leaves tokens already issued working until
they expire and no others.

    zig build && python3 test/operations/directory_e2e.py
"""
import base64
import contextlib
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test", "test/replay"):
    sys.path.insert(0, str(ROOT / directory))
from bind import bind  # noqa: E402
import replay  # noqa: E402

BIN = ROOT / "zig-out/bin"
DEX = "dexidp/dex@sha256:65b72ca0f4b0bf6d4ada84ec21da8851782563404ac7b8f926923d27ceced9ab"
LDAP = "osixia/openldap@sha256:b804ae8b3f3e50be7315916e929ad7b21897a2f7eb3a482096967f509c61d264"
BASE = "dc=example,dc=org"
CLIENT = "pggql-operators"
CONSOLE, ORIGIN = "pggql-console", "http://localhost:5173"
LIFETIME = 30


def main():
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        directory.chmod(0o755)
        password, client_secret = (secrets.token_hex(16) for _ in range(2))
        secret = secrets.token_hex(32)
        net = "pggql-directory-" + secrets.token_hex(4)
        replay.docker("network", "create", net)
        scope.callback(replay.docker, "network", "rm", net)

        def start(*args):
            cid = replay.docker("run", "-d", "--network", net, *args)
            scope.callback(replay.docker, "rm", "-f", "-v", cid)
            return cid

        db = start("-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        ldap = start("--network-alias", "ldap", LDAP)

        def generated():
            found = re.search(r"Generated database root password: (\S+)", replay.docker("logs", ldap, stderr=subprocess.STDOUT))
            return found and found.group(1)

        replay.wait(generated, "the directory's password")
        admin_word = generated()
        bind_as = ["-x", "-D", f"cn=admin,{BASE}", "-w", admin_word]

        def directory_tool(tool, *args, text=None):
            return subprocess.run(["docker", "exec", "-i", ldap, tool, *bind_as, *args], input=text,
                                  capture_output=True, text=True, timeout=60)

        replay.wait(lambda: directory_tool("ldapsearch", "-H", "ldap://localhost:3890", "-b", BASE, "-s", "base").returncode == 0, "directory")
        people = {name: secrets.token_hex(8) for name in ("alice", "bob", "carol", "dave")}
        groups = {"pggql-read": ["alice", "dave"], "pggql-operate": ["bob"], "pggql-deploy": ["bob"], "staff": ["carol"]}
        entries = [f"dn: ou=users,{BASE}\nobjectClass: organizationalUnit\nou: users",
                   f"dn: ou=groups,{BASE}\nobjectClass: organizationalUnit\nou: groups"]
        for name, word in people.items():
            entries.append(f"dn: cn={name},ou=users,{BASE}\nobjectClass: inetOrgPerson\ncn: {name}\nsn: {name}\n"
                           f"mail: {name}@example.org\nuserPassword: {word}")
        for group, members in groups.items():
            entries.append(f"dn: cn={group},ou=groups,{BASE}\nobjectClass: groupOfNames\ncn: {group}\n" +
                           "\n".join(f"member: cn={m},ou=users,{BASE}" for m in members))
        added = directory_tool("ldapadd", "-c", "-H", "ldap://localhost:3890", text="\n\n".join(entries) + "\n")
        assert "cn=dave" in directory_tool("ldapsearch", "-LLL", "-H", "ldap://localhost:3890", "-b", BASE, "cn=dave", "dn").stdout, added.stderr
        # carol is in a group that grants nothing.

        port = replay.free_port()
        issuer = f"http://127.0.0.1:{port}/dex"
        config = directory / "dex"
        config.mkdir()
        config.chmod(0o755)
        (config / "config.yaml").write_text(json.dumps({
            "issuer": issuer, "storage": {"type": "memory"},
            "web": {"http": "0.0.0.0:5556", "allowedOrigins": [ORIGIN]},
            "oauth2": {"passwordConnector": "ldap", "skipApprovalScreen": True},
            "expiry": {"idTokens": f"{LIFETIME}s"},
            "staticClients": [{"id": CLIENT, "name": "pg-gql operators", "secret": client_secret,
                               "redirectURIs": ["http://127.0.0.1/callback"]},
                              # A browser keeps no secret: the console is a public client.
                              {"id": CONSOLE, "name": "pg-gql console", "public": True, "redirectURIs": [ORIGIN + "/"]}],
            "connectors": [{"type": "ldap", "id": "ldap", "name": "Directory", "config": {
                "host": "ldap:3890", "insecureNoSSL": True, "bindDN": f"cn=admin,{BASE}", "bindPW": admin_word,
                "usernamePrompt": "Email",
                "userSearch": {"baseDN": f"ou=users,{BASE}", "filter": "(objectClass=inetOrgPerson)", "username": "mail",
                               "idAttr": "DN", "emailAttr": "mail", "nameAttr": "cn"},
                "groupSearch": {"baseDN": f"ou=groups,{BASE}", "filter": "(objectClass=groupOfNames)",
                                "userMatchers": [{"userAttr": "DN", "groupAttr": "member"}], "nameAttr": "cn"}}}]}))
        (config / "config.yaml").chmod(0o644)
        dex = start("-p", f"127.0.0.1:{port}:5556", "-v", f"{config}:/etc/dex:ro", DEX, "dex", "serve", "/etc/dex/config.yaml")
        try:
            replay.wait(lambda: replay.http_ok(issuer + "/.well-known/openid-configuration"), "the identity provider")
        except RuntimeError:
            raise RuntimeError(replay.docker("logs", dex, stderr=subprocess.STDOUT)[-2000:])

        def sign_in(name, word=None):
            body = urllib.parse.urlencode({"grant_type": "password", "scope": "openid email groups",
                                           "username": f"{name}@example.org", "password": word or people[name]}).encode()
            authorization = "Basic " + base64.b64encode(f"{CLIENT}:{client_secret}".encode()).decode()
            request = urllib.request.Request(issuer + "/token", data=body, headers={"authorization": authorization})
            try:
                with urllib.request.urlopen(request, timeout=30) as answer:
                    return answer.status, json.loads(answer.read())
            except urllib.error.HTTPError as refused:
                return refused.code, refused.read().decode()

        def token(name):
            status, answer = sign_in(name)
            assert status == 200, (name, status, answer, replay.docker("logs", dex, stderr=subprocess.STDOUT)[-1500:])
            return answer["id_token"]

        command = ["docker", "exec", "-i", db, "psql", "-qAt", "-v", "ON_ERROR_STOP=1", "-U", "pggql", "-d"]

        def psql(sql):
            done = subprocess.run([*command, "app"], input=sql, capture_output=True, text=True, timeout=60)
            assert done.returncode == 0, (sql, done.stderr)
            return done.stdout.strip()

        replay.wait(lambda: subprocess.run([*command, "pggql", "-c", "CREATE DATABASE app"], capture_output=True).returncode == 0,
                    "database")
        psql("CREATE TABLE todo (id int PRIMARY KEY)")
        db_port = replay.port(db, 5432)
        bind("app", "127.0.0.1", db_port, "pggql", password)
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        environment = dict(clean, PG_GQL_DB_PORT=db_port, PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app",
                           PG_GQL_ADMIN_SECRET=secret, PG_GQL_LISTEN_HOST="127.0.0.1")
        declared = {"version": 1, "tables": ["todo"], "event_triggers": [
            {"name": "added", "table": "todo", "insert": {}, "url": "http://127.0.0.1:9/events", "manual": True}]}
        metadata, plain, catalog = directory / "metadata.json", directory / "plain.json", directory / "catalog.json"
        metadata.write_text(json.dumps(declared))
        plain.write_text(json.dumps({"version": 1, "tables": ["todo"]}))
        targets = directory / "targets.json"
        targets.write_text(json.dumps({"main": {"host": "127.0.0.1", "port": int(db_port), "user": "pggql", "database": "app"}}))

        def run(*args, **more):
            done = subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=60,
                                  env=dict(environment, PGPASSWORD=password, **more))
            assert done.returncode == 0, done.stdout + done.stderr[-1500:]

        run(BIN / "pg-gql-server", PG_GQL_METADATA_FILE=str(plain), PG_GQL_EXPORT_SCHEMA_FILE=str(catalog))
        (directory / "migrations").mkdir()
        run(BIN / "pg-gql", "event-triggers", metadata, catalog, directory / "migrations", "0001_events")
        run(BIN / "pg-gql", "migrate", ROOT / "test/fixtures/project.json", targets, directory / "migrations")

        def serve(**more):
            public, management = replay.free_port(), replay.free_port()
            log = open(directory / f"server-{public}.log", "w+")
            scope.callback(log.close)
            settings = dict(
                environment, PG_GQL_METADATA_FILE=str(metadata), PG_GQL_LISTEN_PORT=public, PG_GQL_MANAGEMENT_PORT=management,
                PG_GQL_MANAGEMENT_HOST="0.0.0.0", PG_GQL_OPERATOR_JWKS_URL=issuer + "/keys",
                PG_GQL_OPERATOR_JWT_ISSUER=issuer, PG_GQL_OPERATOR_JWT_AUDIENCE=CLIENT)
            settings.update(more)
            process = subprocess.Popen([BIN / "pg-gql-server"], stdout=subprocess.DEVNULL, stderr=log, env=settings)
            scope.callback(process.wait, timeout=30)
            scope.callback(process.kill)
            replay.wait(lambda: process.poll() is None and replay.http_ok(f"http://127.0.0.1:{management}/healthz"), "server")
            return management

        management = serve(PG_GQL_OPERATOR_GROUP_SCOPES="pggql-read=read,pggql-operate=operate,pggql-deploy=deploy",
                           PG_GQL_OPERATOR_NAME_CLAIM="email")

        def call(path, bearer=None, body=None):
            headers = {"content-type": "application/json", **({"authorization": "Bearer " + bearer} if bearer else {})}
            request = urllib.request.Request(f"http://127.0.0.1:{management}{path}",
                                             data=None if body is None else json.dumps(body).encode(), headers=headers)
            try:
                with urllib.request.urlopen(request, timeout=20) as answer:
                    return answer.status, answer.read().decode()
            except urllib.error.HTTPError as refused:
                return refused.code, refused.read().decode()

        invoke = {"trigger": "added", "payload": 1}

        def revision():
            return json.loads(call("/revision", token("alice"))[1])["revision"]

        def can(bearer):
            """What a bearer may do: read, operate, deploy and scrape."""
            return {"read": call("/revision", bearer)[0] == 200, "operate": call("/events/invoke", bearer, invoke)[0] == 200,
                    "deploy": call("/revision", bearer, {"expected": revision(), "metadata": declared})[0] == 200,
                    "scrape": call("/metrics", bearer)[0] == 200}

        # A group grants what the map says and nothing else.
        assert can(token("alice")) == {"read": True, "operate": False, "deploy": False, "scrape": False}
        assert can(token("bob")) == {"read": False, "operate": True, "deploy": True, "scrape": False}
        carol = token("carol")
        assert can(carol) == {"read": False, "operate": False, "deploy": False, "scrape": False}
        assert call("/revision", carol)[0] == 403
        assert call("/revision")[0] == 401

        # A person signs in to the console with the same directory: the code and
        # PKCE flow the console runs, and its token on the listener it manages.
        signed = subprocess.run(
            ["node", "--experimental-strip-types", str(ROOT / "test/operations/console_signin.mjs")], capture_output=True,
            text=True, timeout=60, env=dict(clean, ISSUER=issuer, CLIENT=CONSOLE, REDIRECT=ORIGIN + "/",
                                            EMAIL="alice@example.org", PASSWORD=people["alice"]))
        assert signed.returncode == 0, signed.stderr[-1500:]
        session = json.loads(signed.stdout)
        assert session["name"] == "alice@example.org", session["name"]
        console = serve(PG_GQL_OPERATOR_GROUP_SCOPES="pggql-read=read,pggql-deploy=deploy", PG_GQL_OPERATOR_NAME_CLAIM="email",
                        PG_GQL_OPERATOR_JWT_AUDIENCE=CONSOLE, PG_GQL_MANAGEMENT_HOST="127.0.0.1",
                        PG_GQL_CONSOLE_ORIGIN=ORIGIN)

        def browser(url, method="GET", **headers):
            request = urllib.request.Request(url, method=method, headers=dict({"origin": ORIGIN}, **headers))
            try:
                with urllib.request.urlopen(request, timeout=20) as answer:
                    return answer.status, answer.headers
            except urllib.error.HTTPError as refused:
                return refused.code, refused.headers

        # The provider and the listener both answer the console's origin.
        assert browser(issuer + "/token", "OPTIONS", **{"access-control-request-method": "POST"})[1]["access-control-allow-origin"] == ORIGIN
        listener = f"http://127.0.0.1:{console}/revision"
        allowed = browser(listener, "OPTIONS", **{"access-control-request-method": "GET",
                                                  "access-control-request-headers": "authorization"})[1]
        assert allowed["access-control-allow-origin"] == ORIGIN and "authorization" in allowed["access-control-allow-headers"]
        status, headers = browser(listener, authorization="Bearer " + session["token"])
        assert status == 200 and headers["access-control-allow-origin"] == ORIGIN, status

        # The directory refuses what it should before pg-gql is asked.
        for who, word in (("alice", "wrong"), ("nobody", "x")):
            assert sign_in(who, word)[0] != 200, who

        # A group taken away is felt at the next token; the last one lasts until it expires.
        old = token("dave")
        assert call("/revision", old)[0] == 200
        expires = json.loads(base64.urlsafe_b64decode(old.split(".")[1] + "==="))["exp"]
        removed = directory_tool("ldapmodify", "-H", "ldap://localhost:3890", text=(
            f"dn: cn=pggql-read,ou=groups,{BASE}\nchangetype: modify\ndelete: member\n"
            f"member: cn=dave,ou=users,{BASE}\n"))
        assert removed.returncode == 0, removed.stdout + removed.stderr
        assert call("/revision", token("dave"))[0] == 403
        assert call("/revision", old)[0] == 200
        time.sleep(max(expires - time.time(), 0) + 1.5)
        assert call("/revision", old)[0] == 401

        # The directory away, no one new signs in and no one issued is turned out.
        alice = token("alice")
        replay.docker("kill", ldap)
        assert sign_in("alice")[0] != 200
        assert call("/revision", alice)[0] == 200
        # And the provider away: the keys it signed with are still believed.
        replay.docker("kill", dex)
        assert call("/revision", alice)[0] == 200
        assert call("/revision", "x.y.z")[0] == 401

        # Every change is on record, by the name the provider gave.
        entries = json.loads(call("/audit", alice)[1])
        actors = {(e["actor"], e["path"]) for e in entries}
        assert ("user:bob@example.org", "/events/invoke") in actors and ("user:bob@example.org", "/revision") in actors, entries
        assert not [e for e in entries if e["actor"].startswith("user:alice") and e["path"] != "/audit"], entries
    print("directory sign-in passed: groups to scopes, named audit, revocation, directory and provider outage")


if __name__ == "__main__":
    main()
