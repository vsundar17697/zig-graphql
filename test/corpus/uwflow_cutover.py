"""The UW Flow cutover rehearsal (G4.08): Hasura v2 serves the pilot until the middle of its scenario,
the old writer is fenced, and pg-gql carries on from the same database.

Hasura v2 runs on the pilot's migrations and metadata as its own login, `old_app`, and answers the
first steps of the saved scenario (reads and the first review writes). Then that login is
disabled and signed out: v2's next write is refused and no row moves. The metadata v2 holds is
exported live and converted, together with the application's operations; pg-gql serves the same
database and answers the remaining steps as v2 answered them when it ran the whole scenario,
and the rows left are the ones v2 left. Last, a dump of the database (v2 and its server gone)
is restored on another server and answers what the first one did.

    python3 test/corpus/uwflow_cutover.py --sources zig-out/pilots

Sources are data: nothing in them is run, only read.
"""
import argparse
import contextlib
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import tempfile

import pilots
from pilots import CLAIMS, PINS, metadata_from_directory, normalize, read_documents, sign
import replay
from replay import free_port, http_ok, port, post, wait
from todo_migration import AUDIENCE, ISSUER, token
from uwflow_migration import NOT_COMPARED, same

ROOT = pilots.ROOT
BIN = ROOT / "zig-out/bin"
CASE = pilots.HERE / "pilots/uwflow"
# The first step v2 does not answer: everything before it is served by v2, everything from it by pg-gql.
HANDOVER = "review-liked"


def docker(*args):
    return replay.docker(*args)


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
    declared = metadata_from_directory(project / "metadata")
    steps = scenario["steps"]
    handover = next(i for i, step in enumerate(steps) if step["id"] == HANDOVER)
    identities = scenario["identities"]
    password, signing, operator = secrets.token_hex(16), secrets.token_hex(32), secrets.token_hex(16)
    clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}

    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        net = "pg-gql-uwflow-cutover-" + secrets.token_hex(4)
        docker("network", "create", net)
        scope.callback(docker, "network", "rm", net)
        running = []

        def remove(cid):
            subprocess.run(["docker", "rm", "-f", "-v", cid], capture_output=True)

        def start(*args):
            cid = docker("run", "-d", "--network", net, *args)
            running.append(cid)
            scope.callback(remove, cid)
            return cid

        def database(*args):
            cid = start(*args, "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + password,
                        replay.POSTGRES)
            wait(lambda: subprocess.run(["docker", "exec", cid, "psql", "-h", "127.0.0.1", "-U", "pggql", "-d", "postgres", "-c", "select 1"],
                                        capture_output=True).returncode == 0, "database startup")
            return cid

        def psql(container, sql, name="app", flags=("-t", "-A")):
            done = subprocess.run(["docker", "exec", "-i", container, "psql", "-q", "-v", "ON_ERROR_STOP=1", "-U", "pggql", "-d", name, *flags],
                                  input=sql, text=True, capture_output=True, timeout=300)
            assert done.returncode == 0, (sql[:200], done.stderr[-800:])
            return done.stdout.strip()

        source = database("--network-alias", "fixture")
        psql(source, f"CREATE ROLE old_app LOGIN PASSWORD '{password}'; CREATE DATABASE hge; CREATE DATABASE app", "postgres")
        ups = []
        for d in (project / "migrations/default").iterdir():
            if (d / "up.sql").exists():
                ups.append((int(d.name.split("_")[0]), d / "up.sql"))
            elif d.name.endswith(".up.sql"):
                ups.append((int(d.name.split("_")[0]), d))
        for _, path in sorted(ups):
            psql(source, path.read_text())
        # v2 writes as `old_app`, so that login is what gets fenced; the metadata lives in its own database.
        psql(source, """DO $$ DECLARE s text; BEGIN
            FOR s IN SELECT nspname FROM pg_namespace WHERE nspname NOT LIKE 'pg\\_%' AND nspname <> 'information_schema' LOOP
                EXECUTE format('GRANT USAGE ON SCHEMA %I TO old_app', s);
                EXECUTE format('GRANT ALL ON ALL TABLES IN SCHEMA %I TO old_app', s);
                EXECUTE format('GRANT ALL ON ALL SEQUENCES IN SCHEMA %I TO old_app', s);
                EXECUTE format('GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA %I TO old_app', s);
            END LOOP; END $$;
            GRANT CREATE ON SCHEMA public TO old_app; GRANT CREATE ON DATABASE app TO old_app""")
        # The old application owns what it refreshes (the rating views) and writes.
        psql(source, """DO $$ DECLARE r record; BEGIN
            FOR r IN SELECT c.relname, n.nspname, c.relkind FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                     WHERE n.nspname NOT LIKE 'pg\\_%' AND n.nspname <> 'information_schema' AND c.relkind IN ('m', 'r')
                       AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = c.oid AND d.deptype = 'e') LOOP
                EXECUTE format('ALTER %s %I.%I OWNER TO old_app', CASE r.relkind WHEN 'm' THEN 'MATERIALIZED VIEW' ELSE 'TABLE' END, r.nspname, r.relname);
            END LOOP; END $$""")
        old_url = f"postgres://old_app:{password}@fixture:5432/app"
        flags = {"HASURA_GRAPHQL_ENABLE_TELEMETRY": "false", "HASURA_GRAPHQL_ADMIN_SECRET": operator,
                 "HASURA_GRAPHQL_DATABASE_URL": old_url,
                 "HASURA_GRAPHQL_METADATA_DATABASE_URL": f"postgres://pggql:{password}@fixture:5432/hge",
                 "HASURA_GRAPHQL_JWT_SECRET": json.dumps({"type": "HS256", "key": signing, "claims_namespace": CLAIMS}),
                 "HASURA_GRAPHQL_UNAUTHORIZED_ROLE": "anonymous", "HASURA_GRAPHQL_DEV_MODE": "true"}
        for name in sorted(set(re.findall(r"'from_env': '(\w+)'", repr(declared)))):
            flags[name] = old_url
        hge = start("-p", "127.0.0.1::8080", *[i for k, v in flags.items() for i in ("-e", f"{k}={v}")], replay.HASURA)
        old = "http://127.0.0.1:" + port(hge, 8080)
        wait(lambda: http_ok(old + "/healthz"), "Hasura startup")

        def admin(body):
            answer = post(old + "/v1/metadata", body, {"x-hasura-admin-secret": operator})
            assert answer["status"] == 200, answer
            return answer["body"]

        admin({"type": "replace_metadata", "version": 2, "args": {"allow_inconsistent_metadata": False, "metadata": declared}})
        assert admin({"type": "get_inconsistent_metadata", "args": {}})["is_consistent"]
        psql(source, (CASE / "seed.sql").read_text())

        def old_headers(step):
            who = step.get("as")
            if who is None:
                return {"x-hasura-role": "anonymous"}
            identity = identities[who]
            if step.get("admin"):
                return {"x-hasura-admin-secret": operator}
            signed = sign(signing, identity["id"], identity["role"], identity.get("allowed", [identity["role"]]), -60 if step.get("expired") else 3600)
            if step.get("tampered"):
                signed = signed[:-4] + ("AAAA" if not signed.endswith("AAAA") else "BBBB")
            headers = {"authorization": "Bearer " + signed}
            if step.get("role"):
                headers["x-hasura-role"] = step["role"]
            return headers

        def ask_old(step):
            body = {"query": documents[step["op"]]["text"] if "op" in step else step["query"]}
            if step.get("variables") is not None:
                body["variables"] = step["variables"]
            return post(old + "/v1/graphql", body, old_headers(step))

        def rows(container=None):
            return {t["name"]: normalize(json.loads(psql(
                container or source, f"SELECT coalesce(jsonb_agg(to_jsonb(t) ORDER BY {t['order']}), '[]') FROM {t['name']} t")))
                for t in scenario["tables"]}

        # Before the cutover the old service answers its clients as it was recorded to.
        for step in steps[:handover]:
            if step["id"] in NOT_COMPARED:
                continue
            answer = ask_old(step)
            body = normalize(answer["body"])
            if step.get("sql"):
                body = {"response": body, "after": json.loads(psql(source, step["sql"]) or "null")}
            got = {"status": answer["status"], "body": body}
            assert got == saved["results.json"][step["id"]], (step["id"], json.dumps(got)[:600], json.dumps(saved["results.json"][step["id"]])[:600])

        # Fence the old writer: it cannot sign in again, and is signed out. Its next write is refused.
        psql(source, "ALTER ROLE old_app NOLOGIN", "postgres")
        psql(source, "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = 'old_app'", "postgres")
        fenced = rows()
        for attempt in range(3):
            late = ask_old(steps[handover])
            assert late["status"] != 200 or "errors" in late["body"], late
        assert rows() == fenced, "a row moved after the fence"
        assert psql(source, "SELECT count(*) FROM pg_stat_activity WHERE usename = 'old_app'", "postgres") == "0"

        # What v2 holds now is what is converted: the same project as the metadata directory gives.
        live = admin({"type": "export_metadata", "version": 2, "args": {}})
        catalog = directory / "catalog.json"
        live_tables = live["metadata"]["sources"][0]["tables"]
        tracked = ",".join(f"{t['table']['schema']}.{t['table']['name']}" for t in live_tables)
        functions = ",".join(f["function"]["name"] for f in live["metadata"]["sources"][0].get("functions", []))

        def settings(container, **extra):
            return dict(clean, PG_GQL_DB_HOST="127.0.0.1", PG_GQL_DB_PORT=port(container, 5432), PG_GQL_DB_USER="pggql",
                        PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app", PG_GQL_ADMIN_SECRET=operator,
                        PG_GQL_LISTEN_HOST="127.0.0.1", PG_GQL_UNAUTHORIZED_ROLE="anonymous", PG_GQL_JWT_HS256_KEY=signing,
                        PG_GQL_JWT_ISSUER=ISSUER, PG_GQL_JWT_AUDIENCE=AUDIENCE, **extra)

        exported_catalog = subprocess.run([str(BIN / "pg-gql-server")], capture_output=True, text=True, timeout=120,
                                          env=dict(clean, PG_GQL_DB_PORT=port(source, 5432), PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app",
                                                   PG_GQL_TRACKED_TABLES=tracked, PG_GQL_EXPORT_FUNCTIONS=functions,
                                                   PG_GQL_EXPORT_SCHEMA_FILE=str(catalog)))
        assert exported_catalog.returncode == 0, exported_catalog.stderr[-1500:]

        def cli(*args, expect=0):
            done = subprocess.run([str(BIN / "pg-gql"), *map(str, args)], capture_output=True, text=True, timeout=300,
                                  env=dict(clean, PGPASSWORD=password))
            assert done.returncode == expect, (args, done.returncode, done.stdout[-3000:], done.stderr[-1500:])
            return json.loads(done.stdout)

        clients = directory / "clients-in"
        clients.mkdir()
        for name, doc in documents.items():
            (clients / f"{name}.graphql").write_text(doc["text"])
        exported = directory / "v2-live.json"
        exported.write_text(json.dumps(live))
        converted = directory / "converted"
        report = cli("convert", exported, catalog, converted, "--project", "uwflow", "--isolation", "database", "--clients", clients)
        assert report["ok"] and not report["problems"], report
        (directory / "declared.json").write_text(json.dumps(declared))
        from_directory = cli("convert", directory / "declared.json", catalog, directory / "converted-declared",
                             "--project", "uwflow", "--isolation", "database", "--clients", clients)
        assert from_directory["semantic_hash"] == report["semantic_hash"], (from_directory["semantic_hash"], report["semantic_hash"])

        targets = directory / "targets.json"
        targets.write_text(json.dumps({"main": {"host": "127.0.0.1", "port": int(port(source, 5432)), "user": "pggql", "database": "app"}}))
        cli("setup", converted / "project/tenancy.json", targets)

        @contextlib.contextmanager
        def serving(container):
            listen = free_port()
            with (directory / "server.log").open("w") as sink:
                process = subprocess.Popen([str(BIN / "pg-gql-server")], stdout=subprocess.DEVNULL, stderr=sink,
                                           env=settings(container, PG_GQL_LISTEN_PORT=listen,
                                                        PG_GQL_METADATA_FILE=str(converted / "project/metadata.json")))
            try:
                url = "http://127.0.0.1:" + listen
                wait(lambda: process.poll() is not None or http_ok(url + "/readyz"), "pg-gql startup")
                assert process.poll() is None, (directory / "server.log").read_text()
                yield url
            finally:
                process.terminate()
                process.wait(timeout=10)

        def ask(url, step, text=None):
            headers = {}
            if step.get("admin"):
                headers["x-hasura-admin-secret"] = operator
            elif step.get("as") is not None:
                signed = token(signing, str(identities[step["as"]]["id"]), "user", -60 if step.get("expired") else 3600)
                if step.get("tampered"):
                    signed = signed[:-4] + ("AAAA" if not signed.endswith("AAAA") else "BBBB")
                headers["authorization"] = "Bearer " + signed
            if step.get("role"):
                headers["x-hasura-role"] = step["role"]
            text = text or ((converted / "clients" / f"{step['op']}.graphql").read_text() if "op" in step else step["query"])
            body = {"query": text}
            if step.get("variables") is not None:
                body["variables"] = step["variables"]
            return post(url + "/v1/graphql", body, headers)

        with serving(source) as url:
            # The rest of the scenario, from the row v2 left, answers as when v2 served all of it.
            compared, differences, numerics = 0, [], []
            for step in steps[handover:]:
                if step["id"] in NOT_COMPARED:
                    continue
                answer = ask(url, step)
                body = normalize(answer["body"])
                failed = answer["status"] != 200 or "errors" in body
                expected = saved["results.json"][step["id"]]
                was_refused = expected["status"] != 200 or "errors" in expected["body"]
                effect = json.loads(psql(source, step["sql"]) or "null") if step.get("sql") else None
                if was_refused:
                    if not failed:
                        differences.append((step["id"], "v2 refused, pg-gql answered", json.dumps(body)[:300]))
                elif failed:
                    differences.append((step["id"], "v2 answered, pg-gql refused", json.dumps(body)[:500]))
                else:
                    if step.get("sql"):
                        body = {"response": body, "after": effect}
                    if not same(expected["body"], body, numerics):
                        differences.append((step["id"], "answers differ", "\n    v2     " + json.dumps(expected["body"])[:500],
                                            "\n    pg-gql " + json.dumps(body)[:500]))
                    compared += 1
            assert not differences, "\n" + "\n".join(" ".join(map(str, d)) for d in differences)
            assert rows() == {k: saved["final_rows.json"][k] for k in rows()}, "the rows differ from what v2 left"

            # Nothing of the old service's other routes is served.
            for method, path in (("POST", "/v1/query"), ("POST", "/v2/query"), ("POST", "/v1/metadata"), ("POST", "/v1alpha1/graphql")):
                assert post(url + path, {"type": "export_metadata", "args": {}}, {"x-hasura-admin-secret": operator})["status"] == 404, path
            stale = post(url + "/v1/graphql", {"variables": {}, "extensions": {"persistedQuery": {"version": 1, "sha256Hash": "0" * 64}}},
                         {"x-hasura-admin-secret": operator})
            assert "PersistedQueryNotFound" in json.dumps(stale["body"]), stale

            reads = [s for s in steps if s["id"] in ("user", "swaps", "refetch-user-review")]
            assert len(reads) == 3
            before = {s["id"]: ask(url, s)["body"] for s in reads}
            assert all("errors" not in b for b in before.values()), before

        # Restore into another server, with v2 and the database it ran on gone.
        dump = directory / "app.dump"
        with dump.open("wb") as handle:
            subprocess.run(["docker", "exec", source, "pg_dump", "-U", "pggql", "-Fc", "app"], check=True, stdout=handle, timeout=300)
        expected = rows()
        for cid in (hge, source):
            remove(cid)
            running.remove(cid)
        target = database()
        psql(target, "CREATE DATABASE app", "postgres")
        with dump.open("rb") as handle:
            subprocess.run(["docker", "exec", "-i", target, "pg_restore", "-U", "pggql", "-d", "app", "--no-owner", "--no-privileges",
                            "--exit-on-error"], check=True, stdin=handle, timeout=300)
        assert psql(target, "SELECT count(*) FROM pg_roles WHERE rolname = 'old_app'", "postgres") == "0"
        with serving(target) as url:
            after = {s["id"]: ask(url, s)["body"] for s in reads}
            assert after == before, {k: (before[k], after[k]) for k in before if before[k] != after[k]}
            assert rows(target) == expected, "the restored rows differ"
        assert expected == {k: saved["final_rows.json"][k] for k in expected}
        print(f"UW Flow cutover rehearsal passed: v2 served {handover} steps, was fenced, pg-gql answered the other "
              f"{compared} as v2 had, and a restore without v2 answered the same")


if __name__ == "__main__":
    main()
