"""The UW Flow front end's own code generator (G4.06) run against the converted project served by pg-gql.

`codegen.js` in the pilot reads the schema over HTTP, checks every GraphQL document in `src/` against it and writes
`src/generated/graphql.tsx`. The saved file came from v2. Here the same generator runs against pg-gql: every document
must validate, and the types it writes are compared with v2's.

    python3 test/corpus/uwflow_client.py --sources zig-out/pilots

Sources are data: nothing in them is run, but the generator, which is their dependency, with its install scripts off.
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
import shutil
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
                    env=dict(base, PG_GQL_LISTEN_PORT=listen,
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


        client = repository / "frontend"
        assert (client / "node_modules").is_dir(), "install the front end's packages first: bun install --frozen-lockfile --ignore-scripts"
        saved = (client / "src/generated/graphql.tsx").read_text()
        config = directory / "codegen.cjs"
        output = directory / "graphql.tsx"
        config.write_text("module.exports = " + json.dumps({
            "schema": [{url + "/v1/graphql": {"headers": {"x-hasura-admin-secret": operator}}}],
            "documents": [str(client / "src/**/*.{ts,tsx}"), "!" + str(client / "src/generated/**")],
            "overwrite": True,
            "generates": {str(output): {"plugins": ["typescript-operations"], "config": {"defaultScalarType": "any", "inlineFragmentTypes": "combine"}}},
        }))
        done = subprocess.run(["bun", "x", "graphql-codegen", "--config", str(config)], cwd=client, capture_output=True, text=True, timeout=600,
                              env=dict(clean, PATH=os.environ["PATH"], HOME=os.environ["HOME"]))
        assert done.returncode == 0, done.stdout[-3000:] + done.stderr[-3000:]
        subprocess.run(["bun", "x", "prettier", "--config", str(client / ".prettierrc.js"), "--write", str(output)], cwd=client, capture_output=True, check=True, timeout=120)
        ours = output.read_text()
        if ours != saved:
            import difflib
            changes = [l for l in difflib.unified_diff(saved.splitlines(), ours.splitlines(), "v2", "pg-gql", n=0, lineterm="") if not l.startswith(("---", "+++", "@@"))]
            (ROOT / "zig-out/uwflow-codegen.diff").write_text("\n".join(changes) + "\n")
            print(f"{len(changes)} changed lines, in zig-out/uwflow-codegen.diff")
            raise SystemExit(1)

        # The explore table, run on what pg-gql answers. Unchanged, it sorts the rating columns
        # backwards (numeric answers as a string: the recorded difference); with the one
        # change `pg-gql convert` names, it sorts as it does on v2's numbers.
        explore = next(d["text"] for n, d in documents.items() if "course_search_index" in d["text"] and "prof_search_index" in d["text"])
        answered = ask(explore, None, None, admin=True)["body"]
        assert "errors" not in answered and answered["data"]["course_search_index"], answered
        answer = write("explore-answer.json", answered)
        probe = client / "src/pages/explorePage/__tests__"
        test = probe / "SearchResults.pggql.test.tsx"
        patch = ROOT / "test/corpus/pilots/uwflow-client/numeric-ratings.patch"
        scope.callback(shutil.rmtree, probe, True)
        probe.mkdir(exist_ok=True)
        shutil.copy(patch.parent / "SearchResults.test.tsx", test)

        def jest():
            return subprocess.run(["bun", "scripts/test.js", "--env=jsdom", "--watchAll=false", str(test)], cwd=client, capture_output=True, text=True,
                                  timeout=600, env=dict(clean, PATH=os.environ["PATH"], HOME=os.environ["HOME"], CI="true", PG_GQL_EXPLORE_ANSWER=str(answer)))
        before = jest()
        assert before.returncode != 0 and "sorts courses by" in before.stderr + before.stdout, "unchanged, the table is expected to sort backwards:\n" + (before.stdout + before.stderr)[-2500:]
        subprocess.run(["git", "-C", str(repository), "apply", str(patch)], check=True)
        scope.callback(subprocess.run, ["git", "-C", str(repository), "apply", "-R", str(patch)], check=True)
        after = jest()
        assert after.returncode == 0, (after.stdout + after.stderr)[-3000:]
        print("UW Flow explore table: backwards on strings, in order with the rating columns converted to numbers")
        print(f"UW Flow client passed: every document validated and {len(saved.splitlines())} generated lines equal v2's")


if __name__ == "__main__":
    main()
