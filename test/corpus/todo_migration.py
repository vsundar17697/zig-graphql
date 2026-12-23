"""The Todo migration (G2.06): the pilot's own metadata, converted to a standard
project, served by pg-gql and used the way the application uses it, by two
signed users.

The pilot corpus (pilots.py) saved what Hasura v2.50.3 returned for each step of
the scenario and the rows it left. Here the same migrations and seed build a
fresh database, `pg-gql convert` turns the metadata and the application's
operations into a project, and the same steps run against that project. Every
step v2 answered must answer identically (timestamps aside) with the same
effect on the rows, every step v2 refused must be refused with the rows
untouched, and the rows left must be the saved ones.

    python3 test/corpus/todo_migration.py --sources zig-out/pilots

Sources are data: nothing in them is run, only read.
"""
import argparse
import base64
import contextlib
import hashlib
import hmac
import json
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "http"))
import pilots  # noqa: E402
from pilots import normalize, read_documents, metadata_from_directory, PINS, CLAIMS
import replay
from replay import docker, free_port, http_ok, port, post, wait
from subscriptions_e2e import Client

ROOT = pilots.ROOT
BIN = ROOT / "zig-out/bin"
CASE = pilots.HERE / "pilots/todo"
TRACKED = "public.users,public.todos,public.online_users"
ISSUER, AUDIENCE = "todo-pilot", "pg-gql"
# What only v2 has: its own admin secret reads, which pg-gql serves to its operator instead.
NOT_COMPARED = {"password-as-admin"}


def token(secret, user, role="user", lifetime=3600):
    def part(value):
        return base64.urlsafe_b64encode(json.dumps(value, separators=(",", ":")).encode()).rstrip(b"=").decode()
    now = int(time.time())
    body = {"iss": ISSUER, "aud": AUDIENCE, "sub": user, "iat": now, "exp": now + lifetime,
            CLAIMS: {"x-hasura-default-role": role, "x-hasura-allowed-roles": [role], "x-hasura-user-id": user}}
    signing = part({"alg": "HS256", "typ": "JWT"}) + "." + part(body)
    mac = hmac.new(secret.encode(), signing.encode(), hashlib.sha256).digest()
    return signing + "." + base64.urlsafe_b64encode(mac).rstrip(b"=").decode()


def main():
    arguments = argparse.ArgumentParser()
    arguments.add_argument("--sources", required=True)
    given = arguments.parse_args()
    pin = PINS["todo"]
    repository = Path(given.sources).resolve() / pin["repo"]
    head = subprocess.run(["git", "-C", str(repository), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    assert head == pin["commit"], f"{repository} is at {head or 'nothing'}, not {pin['commit']}"
    project = repository / pin["project"] / pin["hasura"]
    scenario = json.loads((CASE / "scenario.json").read_text())
    saved = {name: json.loads((CASE / "saved" / name).read_text()) for name in ("results.json", "final_rows.json")}
    documents = read_documents("todo", repository)
    source = metadata_from_directory(project / "metadata")
    password = secrets.token_hex(16)
    secret = secrets.token_hex(32)
    steps = {step["id"]: step for step in scenario["steps"]}
    clean = {k: v for k, v in __import__("os").environ.items() if not k.startswith(("PG", "HASURA_"))}

    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        db = docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                    "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(docker, "rm", "-f", "-v", db)
        wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0,
             "database startup")

        def psql(sql, database="app", flags=()):
            done = subprocess.run(["docker", "exec", "-i", db, "psql", "-q", "-v", "ON_ERROR_STOP=1", "-U", "pggql",
                                   "-d", database, *flags], input=sql, text=True, capture_output=True, timeout=120)
            assert done.returncode == 0, (sql[:200], done.stderr[-800:])
            return done.stdout

        psql("CREATE DATABASE app", "postgres")
        ups = sorted((int(p.name.split("_")[0]), p) for p in (project / "migrations/default").iterdir()
                     if (p / "up.sql").exists() or p.name.endswith(".up.sql"))
        for _, item in ups:
            psql((item / "up.sql" if item.is_dir() else item).read_text())
        psql((CASE / "seed.sql").read_text())

        def write(name, value):
            path = directory / name
            path.write_text(value if isinstance(value, str) else json.dumps(value))
            return path

        base = dict(clean, PG_GQL_DB_PORT=port(db, 5432), PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app",
                    PG_GQL_ADMIN_SECRET=secrets.token_hex(16), PG_GQL_LISTEN_HOST="127.0.0.1",
                    PG_GQL_JWT_HS256_KEY=secret, PG_GQL_JWT_ISSUER=ISSUER, PG_GQL_JWT_AUDIENCE=AUDIENCE)

        def catalog_now(name):
            path = directory / name
            subprocess.run([str(BIN / "pg-gql-server")], check=True, stderr=subprocess.DEVNULL, timeout=60,
                           env=dict(clean, PG_GQL_DB_PORT=base["PG_GQL_DB_PORT"], PG_GQL_DB_PASSWORD=password,
                                    PG_GQL_DB_NAME="app", PG_GQL_TRACKED_TABLES=TRACKED,
                                    PG_GQL_EXPORT_SCHEMA_FILE=str(path)))
            return path

        def cli(*args, expect=0, secret=None):
            done = subprocess.run([str(BIN / "pg-gql"), *map(str, args)], capture_output=True, text=True, timeout=120,
                                  env=dict(clean, PGPASSWORD=password, **({"PG_GQL_ADMIN_SECRET": secret} if secret else {})))
            assert done.returncode == expect, (args, done.returncode, done.stdout[-3000:], done.stderr[-1500:])
            return json.loads(done.stdout)

        catalog = catalog_now("catalog.json")

        # The application's own documents.
        clients = directory / "clients-in"
        clients.mkdir()
        subscriptions = {name for name, doc in documents.items() if doc["kind"] == "subscription"}
        assert subscriptions == {e["op"] for e in scenario["excluded"]}, subscriptions
        for name, doc in documents.items():
            (clients / f"{name}.graphql").write_text(doc["text"])

        converted = directory / "converted"
        report = cli("convert", write("v2.json", source), catalog, converted, "--project", "todo",
                     "--isolation", "database", "--clients", clients)
        assert report["ok"] and not report["problems"], report
        assert any(e["class"] == "converted" and "read as a boolean" in e["note"] for e in report["entries"]), "string literal"
        assert {c["path"] for c in report["clients"]} == {f"{n}.graphql" for n in documents}

        targets = write("targets.json", {"main": {"host": "127.0.0.1", "port": int(base["PG_GQL_DB_PORT"]),
                                                  "user": "pggql", "database": "app"}})
        cli("setup", converted / "project/tenancy.json", targets)
        declared = json.loads((converted / "project/tenancy.json").read_text())
        manifest = dict(declared, serves="main", members=[
            {"issuer": ISSUER, "subject": who, "tenant": "main", "roles": ["user"]} for who in ("user-alice", "user-bob")])
        tenancy = write("tenancy.json", manifest)

        def serve(metadata=None, management=None):
            listen = free_port()
            with (directory / "server.log").open("w") as sink:
                process = subprocess.Popen(
                    [str(BIN / "pg-gql-server")], stdout=subprocess.DEVNULL, stderr=sink,
                    env=dict(base, PG_GQL_LISTEN_PORT=listen, PG_GQL_TENANCY_PATH=str(tenancy),
                             PG_GQL_METADATA_FILE=str(metadata or converted / "project/metadata.json"),
                             **({"PG_GQL_MANAGEMENT_PORT": management} if management else {})))
            scope.callback(process.wait, timeout=10)
            scope.callback(process.terminate)
            url = "http://127.0.0.1:" + listen
            wait(lambda: process.poll() is not None or http_ok(url + "/readyz"), "server")
            assert process.poll() is None, (directory / "server.log").read_text()
            return process, url

        process, url = serve()

        def ask(text, variables, who, role=None, **how):
            headers = {}
            if who is not None:
                signed = token(secret, steps_user(who), "user", -60 if how.get("expired") else 3600)
                if how.get("tampered"):
                    signed = signed[:-4] + ("AAAA" if not signed.endswith("AAAA") else "BBBB")
                headers["authorization"] = "Bearer " + signed
            if role:
                headers["x-hasura-role"] = role
            body = {"query": text}
            if variables is not None:
                body["variables"] = variables
            return post(url + "/v1/graphql", body, headers)

        identities = scenario["identities"]

        def steps_user(who):
            return who if who not in identities else str(identities[who]["id"])

        compared = refusals = 0
        for step in scenario["steps"]:
            if step["id"] in NOT_COMPARED:
                continue
            text = documents[step["op"]]["text"] if "op" in step else step["query"]
            if "op" in step:
                text = (converted / "clients" / f"{step['op']}.graphql").read_text()
            how = {k: step[k] for k in ("expired", "tampered") if step.get(k)}
            answer = ask(text, step.get("variables"), step.get("as"), step.get("role"), **how)
            body = normalize(answer["body"])
            failed = answer["status"] != 200 or "errors" in body
            expected = saved["results.json"][step["id"]]
            was_refused = expected["status"] != 200 or "errors" in expected["body"]
            effect = json.loads(psql(step["sql"], flags=["-t", "-A"]).strip() or "null") if step.get("sql") else None
            if was_refused:
                assert failed, (step["id"], "v2 refused this step, pg-gql answered", answer)
                refusals += 1
            else:
                assert not failed, (step["id"], "v2 answered this step, pg-gql refused", answer)
                if step.get("sql"):
                    body = {"response": body, "after": effect}
                assert body == expected["body"], (step["id"], "\n  v2     " + json.dumps(expected["body"])[:700],
                                                  "\n  pg-gql " + json.dumps(body)[:700])
                compared += 1

        rows = {}
        for table in scenario["tables"]:
            rows[table["name"]] = normalize(json.loads(psql(
                f"SELECT coalesce(jsonb_agg(to_jsonb(t) ORDER BY {table['order']}), '[]') FROM {table['name']} t", flags=["-t", "-A"])))
        # The pilot's corpus rolled the password migration down and up after seeding, which empties
        # that column; the migrated side never did, so its passwords are the seed's.
        assert [u.pop("password") for u in rows["public.users"]] == ["fixture-only-alice", "fixture-only-bob"]
        for user in saved["final_rows.json"]["public.users"]:
            assert user.pop("password") is None
        for name in rows:
            assert rows[name] == saved["final_rows.json"][name], (
                f"{name} differs from what v2 left\n  v2     {json.dumps(saved['final_rows.json'][name])}\n  pg-gql {json.dumps(rows[name])}")

        # An empty select filter is every row, not none, and the owner preset cannot be overridden.
        everyone = ask("{ users(order_by: {id: asc}) { id name } }", None, "alice")
        assert [u["id"] for u in everyone["body"]["data"]["users"]] == ["user-alice", "user-bob"], everyone

        # The application's subscriptions, as its client makes them, are told of what others do.
        live = Client(int(url.rpartition(":")[2]))
        live.send({"type": "connection_init", "payload": {"headers": {"Authorization": "Bearer " + token(secret, "user-alice", "user", 3600)}}})
        assert live.read() == {"type": "connection_ack"}
        for name in sorted(subscriptions):
            live.subscribe(name, (converted / "clients" / f"{name}.graphql").read_text())
            live.next(name)
        psql("INSERT INTO todos (title, is_public, user_id, created_at) VALUES ('live', true, 'user-bob', '2100-01-01')")
        newest = live.next("notifyNewPublicTodos")["data"]["todos"]
        assert len(newest) == 1 and newest[0]["created_at"].startswith("2100-01-01"), newest
        psql("UPDATE users SET last_seen = now() WHERE id = 'user-bob'")
        online = live.next("getOnlineUsers")["data"]["online_users"]
        assert "user-bob" in [entry["id"] for entry in online] and all(entry["user"]["name"] for entry in online), online
        live.socket.close()
        psql("DELETE FROM todos WHERE title = 'live'")

        # A column added later stays hidden until it is granted.
        psql("ALTER TABLE todos ADD COLUMN pinned boolean NOT NULL DEFAULT false")
        process.terminate()
        process.wait(timeout=10)
        process, url = serve()
        schema = ask("{ __type(name: \"todos\") { fields { name } } }", None, "alice")
        names = {f["name"] for f in schema["body"]["data"]["__type"]["fields"]}
        assert "pinned" not in names and "title" in names, names
        hidden = ask("{ todos { id pinned } }", None, "alice")
        assert hidden["body"]["errors"][0]["extensions"]["code"] == "validation-failed" and "data" not in hidden["body"], hidden

        # A changed default is the database's, and a trigger's rewrite is what the caller sees.
        psql("ALTER TABLE todos ALTER COLUMN is_public SET DEFAULT true; "
             "CREATE FUNCTION shout() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.title := upper(NEW.title); RETURN NEW; END $$; "
             "CREATE TRIGGER shout BEFORE INSERT ON todos FOR EACH ROW EXECUTE FUNCTION shout()")
        process.terminate()
        process.wait(timeout=10)
        process, url = serve()
        made = ask("mutation { insert_todos(objects: {title: \"quiet\"}) { returning { id title is_public user_id } } }", None, "bob")
        row = made["body"]["data"]["insert_todos"]["returning"][0]
        assert row["title"] == "QUIET" and row["is_public"] is True and row["user_id"] == "user-bob", made
        stored = json.loads(psql(f"SELECT to_jsonb(t) FROM todos t WHERE id = {row['id']}", flags=["-t", "-A"]))
        assert stored["title"] == "QUIET" and stored["pinned"] is False, stored
        spoof = ask("mutation { insert_todos(objects: {title: \"x\", user_id: \"user-alice\"}) { affected_rows } }", None, "bob")
        assert "errors" in spoof["body"], spoof

        # Rehearsal: the same import twice has one digest, a stale upgrade is refused, and the
        # revision it replaced comes back whole.
        process.terminate()
        process.wait(timeout=10)
        later = catalog_now("catalog-later.json")
        once, twice = (cli("import", write("v2.json", source), later, directory / name) for name in ("once.json", "twice.json"))
        assert (directory / "once.json").read_bytes() == (directory / "twice.json").read_bytes() and once == twice
        digests = {cli("bundle", directory / name, later)["bundle"] for name in ("once.json", "twice.json")}
        assert len(digests) == 1, digests
        # Converting the same inputs twice gives the same project, byte for byte.
        projects = []
        for name in ("again-a", "again-b"):
            projects.append((cli("convert", write("v2.json", source), later, directory / name, "--project", "todo",
                                 "--isolation", "database", "--clients", clients), directory / name))
        assert projects[0][0]["semantic_hash"] == projects[1][0]["semantic_hash"], "converting twice changed the hash"
        for part in ("project/metadata.json", "project/tenancy.json", "report.json"):
            assert (projects[0][1] / part).read_bytes() == (projects[1][1] / part).read_bytes(), part
        assert (projects[0][1] / "project/metadata.json").read_bytes() == (converted / "project/metadata.json").read_bytes(), \
            "a column added later changed the converted metadata"

        served = directory / "served.json"
        served.write_bytes((converted / "project/metadata.json").read_bytes())
        management = free_port()
        process, url = serve(served, management)
        control = "http://127.0.0.1:" + management
        started = cli("status", control, secret=base["PG_GQL_ADMIN_SECRET"])
        assert started["drift"] == "none" and started["revision"] in digests, (started, digests)
        mine = ask("{ todos(order_by: {id: asc}) { id title is_public } }", None, "alice")["body"]
        candidate = json.loads(served.read_text())
        user = next(r for r in candidate["roles"] if r["name"] == "user")
        grant = next(g for g in user["select"] if g["collection"] == "todos")
        grant["columns"] = grant["columns"] + ["pinned"]
        upgraded = cli("apply", control, write("upgrade.json", candidate), "--expect", started["revision"],
                       secret=base["PG_GQL_ADMIN_SECRET"])
        assert upgraded["previous"] == started["revision"] and upgraded["revision"] != started["revision"], upgraded
        pinned = ask("{ todos(order_by: {id: asc}) { id pinned } }", None, "alice")["body"]
        assert "errors" not in pinned and all(t["pinned"] is False for t in pinned["data"]["todos"]), pinned
        # Someone else upgraded first: a writer still holding the old revision is refused.
        stale = cli("apply", control, converted / "project/metadata.json", "--expect", started["revision"], expect=2,
                    secret=base["PG_GQL_ADMIN_SECRET"])
        assert stale["error"] == "RevisionConflict", stale
        assert cli("export", control, started["revision"], secret=base["PG_GQL_ADMIN_SECRET"]) == json.loads(
            (converted / "project/metadata.json").read_text())
        restored = cli("revert", control, started["revision"], "--expect", upgraded["revision"], secret=base["PG_GQL_ADMIN_SECRET"])
        assert restored["revision"] == started["revision"], restored
        assert ask("{ todos(order_by: {id: asc}) { id title is_public } }", None, "alice")["body"] == mine
        assert "errors" in ask("{ todos { pinned } }", None, "alice")["body"], "the old bundle must not serve the new column"

    print(f"todo migration passed: {compared} answers equal v2's, {refusals} refusals, final rows equal, "
          f"later columns hidden, default and trigger honoured, import twice one digest, stale upgrade refused, old bundle restored")


if __name__ == "__main__":
    main()
