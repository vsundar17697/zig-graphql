"""The UW Flow migration (G3.07): the pilot's metadata, tracked functions and
operations converted to a standard project and served by pg-gql.

The pilot corpus (pilots.py) saved what Hasura v2.50.3 returned for each step
of the scenario, among them the application's search over the tracked functions
`search_courses` and `search_profs`, with their grants for the anonymous and
user roles. Here the same migrations and seed build a fresh database, `pg-gql
convert` turns the metadata and all 43 operations into a project, and the same
steps run against it. Every step v2 answered must answer identically, every
step v2 refused must be refused, and the rows left must be the saved ones.

    python3 test/corpus/uwflow_migration.py --sources zig-out/pilots

Sources are data: nothing in them is run, only read.
"""
import argparse
import base64
import contextlib
from decimal import Decimal, InvalidOperation
import hashlib
import hmac
import json
import os
from pathlib import Path
import secrets
import subprocess
import tempfile

import pilots
from pilots import normalize, read_documents, metadata_from_directory, PINS
import replay
from replay import docker, free_port, http_ok, port, post, wait
from todo_migration import token, ISSUER, AUDIENCE

ROOT = pilots.ROOT
BIN = ROOT / "zig-out/bin"
CASE = pilots.HERE / "pilots/uwflow"
# What only v2 has: its admin secret reading raw rows, which pg-gql gives its operator.
NOT_COMPARED = {"join-source-as-admin"}


def same(expected, actual, numerics):
    """Equal, except where v2 answers a JSON number and this engine the same `numeric` as a string, which
    docs/importing.md lists among the known differences. Counted, so the difference stays visible."""
    if isinstance(expected, dict) and isinstance(actual, dict):
        return expected.keys() == actual.keys() and all(same(expected[k], actual[k], numerics) for k in expected)
    if isinstance(expected, list) and isinstance(actual, list):
        return len(expected) == len(actual) and all(same(a, b, numerics) for a, b in zip(expected, actual))
    if isinstance(expected, (int, float)) and not isinstance(expected, bool) and isinstance(actual, str):
        try:
            if Decimal(actual) == Decimal(repr(expected)):
                numerics.append(actual)
                return True
        except InvalidOperation:
            return False
    return expected == actual and type(expected) is type(actual)


def main():
    arguments = argparse.ArgumentParser()
    arguments.add_argument("--sources", required=True)
    given = arguments.parse_args()
    pin = PINS["uwflow"]
    repository = Path(given.sources).resolve() / pin["repo"]
    head = subprocess.run(["git", "-C", str(repository), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    assert head == pin["commit"], f"{repository} is at {head or 'nothing'}, not {pin['commit']}"
    project = repository / pin["project"] / pin["hasura"]
    scenario = json.loads((CASE / "scenario.json").read_text())
    saved = {name: json.loads((CASE / "saved" / name).read_text()) for name in ("results.json", "final_rows.json")}
    documents = read_documents("uwflow", repository)
    source = metadata_from_directory(project / "metadata")
    tables = source["sources"][0]["tables"]
    tracked = ",".join(f"{t['table']['schema']}.{t['table']['name']}" for t in tables)
    functions = ",".join(f["function"]["name"] for f in source["sources"][0]["functions"])
    password = secrets.token_hex(16)
    secret = secrets.token_hex(32)
    operator = secrets.token_hex(16)
    clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}

    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        db = docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                    "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(docker, "rm", "-f", "-v", db)
        wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0,
             "database startup")

        def psql(sql, database="app", flags=()):
            done = subprocess.run(["docker", "exec", "-i", db, "psql", "-q", "-v", "ON_ERROR_STOP=1", "-U", "pggql",
                                   "-d", database, *flags], input=sql, text=True, capture_output=True, timeout=300)
            assert done.returncode == 0, (sql[:200], done.stderr[-800:])
            return done.stdout

        psql("CREATE DATABASE app", "postgres")
        for _, item in sorted((int(p.name.split("_")[0]), p) for p in (project / "migrations/default").iterdir()):
            psql((item / "up.sql").read_text())
        psql((CASE / "seed.sql").read_text())

        def write(name, value):
            path = directory / name
            path.write_text(value if isinstance(value, str) else json.dumps(value))
            return path

        base = dict(clean, PG_GQL_DB_PORT=port(db, 5432), PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app",
                    PG_GQL_ADMIN_SECRET=operator, PG_GQL_LISTEN_HOST="127.0.0.1", PG_GQL_UNAUTHORIZED_ROLE="anonymous",
                    PG_GQL_JWT_HS256_KEY=secret, PG_GQL_JWT_ISSUER=ISSUER, PG_GQL_JWT_AUDIENCE=AUDIENCE)
        catalog = directory / "catalog.json"
        subprocess.run([str(BIN / "pg-gql-server")], check=True, stderr=subprocess.DEVNULL, timeout=120,
                       env=dict(clean, PG_GQL_DB_PORT=base["PG_GQL_DB_PORT"], PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app",
                                PG_GQL_TRACKED_TABLES=tracked, PG_GQL_EXPORT_FUNCTIONS=functions,
                                PG_GQL_EXPORT_SCHEMA_FILE=str(catalog)))

        def cli(*args, expect=0, secret=None):
            done = subprocess.run([str(BIN / "pg-gql"), *map(str, args)], capture_output=True, text=True, timeout=300,
                                  env=dict(clean, PGPASSWORD=password, **({"PG_GQL_ADMIN_SECRET": secret} if secret else {})))
            assert done.returncode == expect, (args, done.returncode, done.stdout[-3000:], done.stderr[-1500:])
            return json.loads(done.stdout)

        clients = directory / "clients-in"
        clients.mkdir()
        for name, doc in documents.items():
            (clients / f"{name}.graphql").write_text(doc["text"])
        converted = directory / "converted"
        report = cli("convert", write("v2.json", source), catalog, converted, "--project", "uwflow",
                     "--isolation", "database", "--clients", clients)
        assert report["ok"] and not report["problems"], report
        assert {c["path"] for c in report["clients"]} == {f"{n}.graphql" for n in documents}, "every operation is converted"
        assert any("takes the name a foreign key would derive" in e["note"] for e in report["entries"]), "review.user"
        # The rating columns the front end sorts change type; the report names them.
        strings = [e["note"].split(": ")[-1] for e in report["entries"] if "answer as strings" in e["note"]]
        assert {"easy", "liked", "useful", "clear", "engaging"} <= {c for note in strings for c in note.split(", ")}, strings

        targets = write("targets.json", {"main": {"host": "127.0.0.1", "port": int(base["PG_GQL_DB_PORT"]),
                                                  "user": "pggql", "database": "app"}})
        cli("setup", converted / "project/tenancy.json", targets)
        # UW Flow has open sign-up, so its own user table is the member list. 9002 is
        # listed as suspended: the list decides for anyone it names.
        identities = scenario["identities"]
        declared = json.loads((converted / "project/tenancy.json").read_text())
        tenancy = write("tenancy.json", dict(
            declared, serves="main",
            registered={"issuer": ISSUER, "table": "public.user", "column": "id", "roles": ["user"]},
            members=[{"issuer": ISSUER, "subject": "9002", "tenant": "main", "roles": ["user"], "suspended": True}]))

        def serve(metadata=None, management=None):
            listen = free_port()
            with (directory / "server.log").open("w") as sink:
                running = subprocess.Popen(
                    [str(BIN / "pg-gql-server")], stdout=subprocess.DEVNULL, stderr=sink,
                    env=dict(base, PG_GQL_LISTEN_PORT=listen, PG_GQL_TENANCY_PATH=str(tenancy),
                             PG_GQL_METADATA_FILE=str(metadata or converted / "project/metadata.json"),
                             **({"PG_GQL_MANAGEMENT_PORT": management} if management else {})))
            scope.callback(running.wait, timeout=10)
            scope.callback(running.terminate)
            where = "http://127.0.0.1:" + listen
            wait(lambda: running.poll() is not None or http_ok(where + "/readyz"), "server")
            assert running.poll() is None, (directory / "server.log").read_text()
            return running, where

        process, url = serve()

        def ask(text, variables, who, role=None, **how):
            headers = {}
            if how.get("admin"):
                headers["x-hasura-admin-secret"] = operator
            elif who is not None:
                signed = token(secret, str(identities[who]["id"]), "user", -60 if how.get("expired") else 3600)
                if how.get("tampered"):
                    signed = signed[:-4] + ("AAAA" if not signed.endswith("AAAA") else "BBBB")
                headers["authorization"] = "Bearer " + signed
            if role:
                headers["x-hasura-role"] = role
            body = {"query": text}
            if variables is not None:
                body["variables"] = variables
            return post(url + "/v1/graphql", body, headers)

        compared = refusals = 0
        differences, numerics = [], []
        for step in scenario["steps"]:
            if step["id"] in NOT_COMPARED:
                continue
            text = (converted / "clients" / f"{step['op']}.graphql").read_text() if "op" in step else step["query"]
            how = {k: step[k] for k in ("expired", "tampered", "admin") if step.get(k)}
            answer = ask(text, step.get("variables"), step.get("as"), step.get("role"), **how)
            body = normalize(answer["body"])
            failed = answer["status"] != 200 or "errors" in body
            expected = saved["results.json"][step["id"]]
            was_refused = expected["status"] != 200 or "errors" in expected["body"]
            effect = json.loads(psql(step["sql"], flags=["-t", "-A"]).strip() or "null") if step.get("sql") else None
            if was_refused:
                if not failed:
                    differences.append((step["id"], "v2 refused, pg-gql answered", json.dumps(body)[:300]))
                refusals += 1
            elif failed:
                differences.append((step["id"], "v2 answered, pg-gql refused", json.dumps(body)[:500]))
            else:
                if step.get("sql"):
                    body = {"response": body, "after": effect}
                if not same(expected["body"], body, numerics):
                    differences.append((step["id"], "answers differ", "\n    v2     " + json.dumps(expected["body"])[:600],
                                        "\n    pg-gql " + json.dumps(body)[:600]))
                compared += 1
        assert not differences, "\n" + "\n".join(" ".join(map(str, d)) for d in differences)

        # The metadata disables introspection for both roles, so each role's schema is read where it is
        # compiled: the same root fields, with the same arguments, as v2 published for it.
        for role in ("anonymous", "user"):
            page, roots, after = None, {}, []
            while True:
                page = cli("describe", converted / "project/metadata.json", catalog, "--role", role, "--limit", 500, *after)
                for root in page["roots"]:
                    roots[(root["operation"], root["name"])] = sorted(root["arguments"])
                    if root["subscription"]:
                        roots[("subscription", root["name"])] = sorted(root["arguments"])
                if not page.get("next"):
                    break
                after = ["--after", page["next"]]
            types = json.loads((CASE / "saved/roles" / f"{role}.schema.json").read_text())["types"]
            published = {}
            for kind, type_name in (("query", "query_root"), ("mutation", "mutation_root"), ("subscription", "subscription_root")):
                for name, signature in types.get(type_name, {}).get("fields", {}).items():
                    if kind == "subscription" and name.endswith("_stream"):
                        continue
                    arguments = signature[1:signature.index(")")]
                    published[(kind, name)] = sorted(a.split(":")[0].strip() for a in arguments.split(", ") if a)
            assert roots.keys() == published.keys(), (role, sorted(roots.keys() ^ published.keys()))
            assert roots == published, (role, {k: (published[k], roots[k]) for k in roots if roots[k] != published[k]})
            print(f"{role}: {len(roots)} root fields, the same names and arguments as v2")

        rows = {}
        for table in scenario["tables"]:
            rows[table["name"]] = normalize(json.loads(psql(
                f"SELECT coalesce(jsonb_agg(to_jsonb(t) ORDER BY {table['order']}), '[]') FROM {table['name']} t", flags=["-t", "-A"])))
        for name in rows:
            assert rows[name] == saved["final_rows.json"][name], (
                f"{name} differs from what v2 left\n  v2     {json.dumps(saved['final_rows.json'][name])[:900]}\n"
                f"  pg-gql {json.dumps(rows[name])[:900]}")


        # An unauthenticated caller is the configured role in this process's tenant and nothing more:
        # naming a role, a user or the operator's secret does not widen it, and a bad token is not anonymous.
        probe = {"query": "{ course(limit: 1) { id } }"}
        assert post(url + "/v1/graphql", probe, {})["body"]["data"]["course"], "anonymous reads public data"
        for headers in ({"x-hasura-role": "user"}, {"x-hasura-admin-secret": operator},
                        {"x-hasura-admin-secret": operator, "x-hasura-role": "user"},
                        {"authorization": "Bearer not-a-token"}):
            answer = post(url + "/v1/graphql", probe, headers)
            assert answer["status"] in (401, 403) and "data" not in answer["body"], (headers, answer)
        hostile = post(url + "/v1/graphql", {"query": "{ user { id } }"},
                       {"x-hasura-tenant-id": "other", "x-hasura-user-id": "1"})
        assert "data" not in hostile["body"], hostile

        def answers(names):
            out = {}
            for name in names:
                step = next(x for x in scenario["steps"] if x["id"] == name)
                text = (converted / "clients" / f"{step['op']}.graphql").read_text() if "op" in step else step["query"]
                out[name] = ask(text, step.get("variables"), step.get("as"), step.get("role"))["body"]
            return out

        # The pilot's last migration rolled down and up over the populated database, and the server
        # restarted on it, answers what it answered before.
        roundtrip = scenario["roundtrip"]
        item = next(p for p in (project / "migrations/default").iterdir() if roundtrip["migration"] in p.name)
        psql(";\n".join(roundtrip["prepare"]) + ";")
        before = answers(roundtrip["replay"])
        rows_before = {t: psql(sql, flags=["-t", "-A"]) for t, sql in roundtrip["rows"].items()}
        process.terminate()
        process.wait(timeout=10)
        psql((item / "down.sql").read_text())
        psql((item / "up.sql").read_text())
        psql(";\n".join(roundtrip["prepare"]) + ";")
        process, url = serve()
        after = answers(roundtrip["replay"])
        assert after == before, {n: (before[n], after[n]) for n in before if before[n] != after[n]}
        assert {t: psql(sql, flags=["-t", "-A"]) for t, sql in roundtrip["rows"].items()} == rows_before

        # An upgrade of the served project goes in by revision: a client document that names a field the
        # new revision withdraws is refused whole, a writer holding the old revision is refused, and
        # reverting brings the old documents back.
        process.terminate()
        process.wait(timeout=10)
        served = directory / "served.json"
        served.write_bytes((converted / "project/metadata.json").read_bytes())
        management = free_port()
        process, url = serve(served, management)
        control = "http://127.0.0.1:" + management
        started = cli("status", control, secret=operator)
        assert started["drift"] == "none", started
        reads = answers(["course-reviews", "course-reviews-user"])
        assert all("errors" not in body for body in reads.values()), reads
        candidate = json.loads(served.read_text())
        user = next(r for r in candidate["roles"] if r["name"] == "user")
        grant = next(g for g in user["select"] if g["collection"] == "review")
        grant["columns"] = [c for c in grant["columns"] if c != "prof_comment"]
        upgraded = cli("apply", control, write("upgrade.json", candidate), "--expect", started["revision"], secret=operator)
        assert upgraded["previous"] == started["revision"] and upgraded["revision"] != started["revision"], upgraded
        stale_client = answers(["course-reviews-user"])["course-reviews-user"]
        assert "data" not in stale_client and stale_client["errors"][0]["extensions"]["code"] == "validation-failed", stale_client
        lost = cli("apply", control, converted / "project/metadata.json", "--expect", started["revision"], expect=2, secret=operator)
        assert lost["error"] == "RevisionConflict", lost
        restored = cli("revert", control, started["revision"], "--expect", upgraded["revision"], secret=operator)
        assert restored["revision"] == started["revision"], restored
        assert answers(["course-reviews", "course-reviews-user"]) == reads, "the old revision answers what it did"

        def status_of(bearer):
            return post(url + "/v1/graphql", {"query": "{ user { id } }"}, {"authorization": "Bearer " + bearer})

        # Someone who signs up while the server runs is a member at once, and stops
        # being one with their row. A signature alone makes nobody a member.
        assert status_of(token(secret, "9001"))["status"] == 403
        psql('INSERT INTO "user" (id, secret_id, first_name, last_name, join_source, join_date) VALUES '
             "(9001, 'syntheticsecr901', 'New', 'Comer', 'email', now()), "
             "(9002, 'syntheticsecr902', 'Sus', 'Pended', 'email', now())")
        newcomer = status_of(token(secret, "9001"))
        assert newcomer["status"] == 200 and {"id": 9001} in newcomer["body"]["data"]["user"], newcomer
        for subject in ("9002", "9999", "not-a-number", "9001 OR true", ""):
            refused = status_of(token(secret, subject))
            assert refused["status"] in (401, 403) and "data" not in refused["body"], (subject, refused)
        psql('DELETE FROM "user" WHERE id IN (9001, 9002)')
        assert status_of(token(secret, "9001"))["status"] == 403
        # The pilot's login service signs no issuer, audience or subject: its tokens
        # are refused, so the cutover has to change what it signs.
        head, body, _ = token(secret, "1").split(".")
        claims = json.loads(base64.urlsafe_b64decode(body + "=" * (-len(body) % 4)))
        for missing in (("iss", "aud", "sub"), ("iss",), ("aud",), ("sub",)):
            unsigned = head + "." + base64.urlsafe_b64encode(json.dumps(
                {k: v for k, v in claims.items() if k not in missing}).encode()).rstrip(b"=").decode()
            signed = unsigned + "." + base64.urlsafe_b64encode(
                hmac.new(secret.encode(), unsigned.encode(), hashlib.sha256).digest()).rstrip(b"=").decode()
            answer = status_of(signed)
            assert answer["status"] == 401 and "data" not in answer["body"], (missing, answer)

        # A tracked function that becomes volatile, or stops returning what the grants name, is refused
        # when the server starts rather than served: the pilot's own search function, changed under it.
        def starts(name, members=None):
            listen_to = free_port()
            log = directory / f"{name}.log"
            with log.open("w") as sink:
                attempt = subprocess.Popen(
                    [str(BIN / "pg-gql-server")], stdout=subprocess.DEVNULL, stderr=sink,
                    env=dict(base, PG_GQL_LISTEN_PORT=listen_to, PG_GQL_TENANCY_PATH=str(members or tenancy),
                             PG_GQL_METADATA_FILE=str(converted / "project/metadata.json")))
            try:
                wait(lambda: attempt.poll() is not None or http_ok(f"http://127.0.0.1:{listen_to}/readyz"), name)
                return attempt.poll() is None, log.read_text()
            finally:
                if attempt.poll() is None:
                    attempt.terminate()
                attempt.wait(timeout=10)

        process.terminate()
        process.wait(timeout=10)
        psql("ALTER FUNCTION search_courses VOLATILE")
        running, said = starts("volatile")
        assert not running and "function search_courses is volatile" in said and "VolatileFunction" in said, said[-800:]
        psql("ALTER FUNCTION search_courses STABLE")
        running, said = starts("stable-again")
        assert running, said[-800:]
        # A member table the server cannot read stops it, rather than refusing everyone.
        misnamed = json.loads(tenancy.read_text())
        misnamed["registered"]["column"] = "no_such_column"
        running, said = starts("misnamed", write("misnamed.json", misnamed))
        assert not running and "RegisteredMembersUnreadable" in said, said[-800:]

    print(f"uwflow migration passed: {compared} answers equal v2's ({len(numerics)} numeric values as strings, "
          f"a documented difference), {refusals} refusals, final rows equal, migration round trip and upgrade rehearsed")


if __name__ == "__main__":
    main()
