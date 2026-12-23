"""The Todo application itself, in a browser, on Hasura v2 and on pg-gql, with
people who sign in at authentik (G4.06, G4.08).

Both engines are given the same provider and the same map of its claims, and
answer the same tokens. Then the application runs against each. Against v2 only
its server's address is changed. Against pg-gql its WebSocket client is too, for
the one docs/importing.md names; its documents are not. The
same clicks must show the same screens, log the same complaints in the browser
(the application has three of its own) and leave the same rows. Last, operators
sign in to the console at the same provider.

    zig build && python3 test/corpus/todo_app.py --sources zig-out/pilots

Runs the application's own packages, without their install scripts, as they were
on one day: it has no lockfile. Needs port 3000, which it names in its source.
"""
import argparse
import contextlib
import difflib
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
for place in ("test", "test/replay", "test/http"):
    sys.path.insert(0, str(ROOT / place))
from authentik import Authentik  # noqa: E402
import pilots  # noqa: E402
from providers_e2e import bearer, call  # noqa: E402
import replay  # noqa: E402

APP, DAY = "http://localhost:3000", "2026-12-01"
CONSOLE = "http://localhost:5173/"
CLIENT = pilots.HERE / "pilots/todo-client"
CLAIMS = {"x-hasura-allowed-roles": {"path": "$.groups"}, "x-hasura-default-role": "user", "x-hasura-user-id": {"path": "$.sub"}}
# The people of the seed under the names authentik gives them, and public tasks for more than one page.
MORE = """UPDATE users SET id = replace(id, 'user-', '');
INSERT INTO todos (title, created_at, is_public, user_id)
  SELECT 'bob: public ' || n, '2026-01-03T00:00:00Z'::timestamptz + n * interval '1 hour', true, 'bob' FROM generate_series(1, 9) n;"""
LEFT = """SELECT json_build_object('todos', (SELECT json_agg(json_build_array(title, is_completed, is_public, user_id) ORDER BY id) FROM todos),
                                   'online', (SELECT json_agg(id ORDER BY id) FROM users WHERE last_seen > now() - interval '5 minutes'))"""


def spoiled(token):
    signed, _, signature = token.rpartition(".")
    return f"{signed}.{'B' if signature[0] == 'A' else 'A'}{signature[1:]}"


def migrations(project):
    found = [(int(p.name.split("_")[0]), p) for p in (project / "migrations/default").iterdir()
             if (p / "up.sql").exists() or p.name.endswith(".up.sql")]
    return ";\n".join((p / "up.sql" if p.is_dir() else p).read_text() for _, p in sorted(found))


def replaced(path, *changes):
    text = path.read_text()
    for old, new in changes:
        assert text.count(old) == 1, (path.name, old)
        text = text.replace(old, new)
    path.write_text(text)


def address(home, url):
    replaced(home / "lib/apolloClient.js", ("https://hasura.io/learn/graphql", url + "/v1/graphql"),
             ("wss://hasura.io/learn/graphql", url.replace("http", "ws") + "/v1/graphql"))


def migrate(home, documents, converted):
    """What docs/importing.md asks of the application, and nothing else."""
    replaced(home / "lib/apolloClient.js",
             ('import { WebSocketLink } from "@apollo/client/link/ws";', 'import { GraphQLWsLink } from "@apollo/client/link/subscriptions";'),
             ("import { SubscriptionClient } from 'subscriptions-transport-ws'", "import { createClient } from 'graphql-ws'"),
             ("new WebSocketLink(", "new GraphQLWsLink("), ("new SubscriptionClient('", "createClient({\n      url: '"),
             ("/learn/graphql', {\n      lazy: true,\n      reconnect: true,", "/learn/graphql',"))
    # `convert` finds nothing in its documents to change, so they stay as they are.
    for name, document in documents.items():
        assert "".join((converted / f"{name}.graphql").read_text().split()) == "".join(document["text"].split()), name


def main():
    arguments = argparse.ArgumentParser()
    arguments.add_argument("--sources", required=True)
    arguments.add_argument("--shots", help="a directory for a picture of each")
    given = arguments.parse_args()
    pin = pilots.PINS["todo"]
    repository = Path(given.sources).resolve() / pin["repo"]
    head = subprocess.run(["git", "-C", str(repository), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    assert head == pin["commit"], f"{repository} is at {head or 'nothing'}, not {pin['commit']}"
    project = repository / pin["project"] / pin["hasura"]
    documents = pilots.read_documents("todo", repository)
    source = pilots.metadata_from_directory(project / "metadata")
    seed = migrations(project) + ";\n" + (pilots.HERE / "pilots/todo/seed.sql").read_text() + MORE
    clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}

    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        provider = Authentik(scope)

        original = directory / "original"
        shutil.copytree(repository / pin["operations"], original, ignore=shutil.ignore_patterns("node_modules", ".next"))
        subprocess.run(["npm", "install", "--ignore-scripts", "--no-audit", "--no-fund", "--loglevel=error", "--before=" + DAY, "graphql-ws@5"],
                       cwd=original, check=True, timeout=600, stdout=subprocess.DEVNULL)

        def configure(metadata, admin):
            admin({"type": "replace_metadata", "version": 2, "args": {"allow_inconsistent_metadata": False, "metadata": metadata}})

        def prepare(_, environment):
            catalog, clients = directory / "catalog.json", directory / "clients"
            subprocess.run([ROOT / "zig-out/bin/pg-gql-server"], check=True, timeout=60, stderr=subprocess.DEVNULL, env=dict(
                environment, PG_GQL_TRACKED_TABLES="public.users,public.todos,public.online_users", PG_GQL_EXPORT_SCHEMA_FILE=str(catalog)))
            clients.mkdir()
            for name, document in documents.items():
                (clients / f"{name}.graphql").write_text(document["text"])
            (directory / "v2.json").write_text(json.dumps(source))
            done = subprocess.run([ROOT / "zig-out/bin/pg-gql", "convert", directory / "v2.json", catalog, directory / "converted",
                                   "--project", "todo", "--isolation", "database", "--clients", clients], capture_output=True, text=True,
                                  timeout=60, env=environment)
            assert done.returncode == 0, done.stdout[-2000:] + done.stderr[-1000:]
            return json.loads((directory / "converted/project/metadata.json").read_text())

        provider.ready()
        manage = replay.free_port()

        def observe(urls, _, psql):
            tokens(provider, urls)
            screens = {}
            for engine, url in urls.items():
                home = directory / engine
                shutil.copytree(original, home, symlinks=True)
                if engine == "zig":
                    migrate(home, documents, directory / "converted/clients")
                address(home, url)
                screens[engine] = use(home, provider, clean, given.shots and Path(given.shots).resolve() / engine)
                screens[engine]["left"] = json.loads(psql(engine, LEFT, "-tA"))
            before, after = (json.dumps(screens[engine], indent=1).splitlines() for engine in ("hge", "zig"))
            assert before == after, "\n".join(difflib.unified_diff(before, after, "v2", "pg-gql", lineterm=""))
            seen = {step["step"]: step for step in screens["zig"]["seen"]}
            assert seen["loads the page again"]["mine"] == ["alice: call home"] and seen["alice sees bob's"]["feed"][0].endswith("bob: hello everyone"), seen
            assert seen["alice sees bob's"]["online"] == ["Alice Example", "Bob Example"] and seen["signs out"]["login"], seen
            assert (len(seen["alice signs in"]["feed"]), len(seen["loads older ones"]["feed"])) == (7, 11), seen
            if given.shots:
                print(json.dumps(screens["zig"], indent=1))
            print(f"the application: {len(screens['zig']['seen'])} steps the same on both")
            console(provider, clean, f"http://127.0.0.1:{manage}")

        audience = {"audience": "app", "issuer": provider.issuer()}
        replay.run_engines(
            [], source, seed, configure, prepare, observe=observe, network=provider.network,
            hasura={"HASURA_GRAPHQL_JWT_SECRET": json.dumps({
                **audience, "claims_map": CLAIMS, "jwk_url": "http://authentik:9000/application/o/app/jwks/"})},
            server=dict(PG_GQL_JWT_ISSUER=audience["issuer"], PG_GQL_JWT_AUDIENCE="app", PG_GQL_JWT_CLAIMS=json.dumps({"map": CLAIMS}),
                        PG_GQL_CORS_ORIGINS=APP, PG_GQL_MANAGEMENT_PORT=manage, PG_GQL_OPERATOR_JWT_ISSUER=provider.issuer("console"),
                        PG_GQL_OPERATOR_JWT_AUDIENCE="console", PG_GQL_OPERATOR_NAME_CLAIM="email",
                        PG_GQL_OPERATOR_GROUP_SCOPES="operator=read"))
    print("todo application passed")


def tokens(provider, urls):
    """One token, both engines: the same rows, or both refuse."""
    alice, bob, carol = (provider.sign_in(name)["access_token"] for name in ("alice", "bob", "carol"))
    other = provider.sign_in("alice", "console")["access_token"]
    mine = "{ todos(where: {is_public: {_eq: false}}, order_by: {id: asc}) { title user_id } }"
    rows = {}
    for what, token, role, answered in (
            ("alice", alice, None, True), ("bob", bob, None, True), ("alice as user", alice, "user", True),
            ("a role she lacks", alice, "manager", False), ("administration", alice, "admin", False),
            ("no groups", carol, None, False), ("a changed signature", spoiled(alice), None, False),
            ("another application's token", other, None, False), ("no token", None, None, False)):
        headers = {**({"authorization": "Bearer " + token} if token else {}), **({"x-hasura-role": role} if role else {})}
        found = {}
        for engine, url in urls.items():
            body = replay.post(url + "/v1/graphql", {"query": mine}, headers)["body"]
            found[engine] = body.get("data", "refused")
        assert found["hge"] == found["zig"] and (found["zig"] != "refused") == answered, (what, found)
        rows[what] = found["zig"]
    assert {row["user_id"] for row in rows["alice"]["todos"]} == {"alice"} and {row["user_id"] for row in rows["bob"]["todos"]} == {"bob"}
    print(f"tokens: {len(rows)} cases the same on both")


def use(home, provider, clean, shots):
    environment = dict(clean, NODE_OPTIONS="--openssl-legacy-provider", NEXT_TELEMETRY_DISABLED="1", DOMAIN=APP,
                       AUTH0_DOMAIN=provider.issuer(), AUTH0_CLIENT_ID="app", AUTH0_CLIENT_SECRET="not-used-by-a-public-client", REDIRECT_URI="/api/callback",
                       SESSION_COOKIE_SECRET=secrets.token_hex(32))
    built = subprocess.run(["npx", "--no-install", "next", "build"], cwd=home, env=environment, capture_output=True, text=True, timeout=600)
    assert built.returncode == 0, built.stdout[-2000:] + built.stderr[-2000:]
    log = home / "server.log"
    with log.open("w") as sink:
        server = subprocess.Popen(["node", "node_modules/next/dist/bin/next", "start", "-p", "3000"], cwd=home, env=environment, stdout=sink, stderr=sink)
    try:
        def up():
            assert server.poll() is None, log.read_text()[-2000:]
            return replay.http_ok(APP + "/")
        replay.wait(up, "the application")
        done = subprocess.run(["node", CLIENT / "drive.mjs"], capture_output=True, text=True, timeout=300,
                              env=dict(clean, APP=APP, SHOTS=str(shots or "")))
    finally:
        server.terminate()
        server.wait(timeout=30)
    assert done.returncode == 0, done.stderr[-3000:]
    answer = json.loads(done.stdout)
    assert not any(problem.startswith("stopped") for problem in answer["problems"]), (answer, log.read_text()[-2000:])
    return answer


def console(provider, clean, management):
    """The console's own code signs an operator in, and a person who is none gets nothing."""
    def revision(token):
        return call(management + "/revision", headers=bearer(token))[0]

    def sign_in(name):
        done = subprocess.run(["node", "--experimental-strip-types", ROOT / "test/operations/console_signin.mjs"], capture_output=True,
                              text=True, timeout=60, env=dict(clean, ISSUER=provider.issuer("console"), CLIENT="console", REDIRECT=CONSOLE,
                                                              SCOPE="openid email profile", EMAIL=name, PASSWORD=name))
        assert done.returncode == 0, done.stderr[-1500:]
        return json.loads(done.stdout)
    session = sign_in("alice")
    assert session["name"] == "alice@example.org", session["name"]
    answers = [revision(token) for token in (session["token"], sign_in("bob")["token"], provider.sign_in("alice")["access_token"])]
    assert answers == [200, 403, 401], answers
    print("console: an operator signs in, others are refused")


if __name__ == "__main__":
    main()
