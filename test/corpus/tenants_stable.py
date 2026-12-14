"""The migrated half of the corpus (G2.10): one logical project, one server per
tenant schema, the stable requests of `cases.json` against the frozen v2
results, and every way a tenant can fail to share the contract."""
import base64
import contextlib
import copy
import hashlib
import hmac
import json
import os
from pathlib import Path
import secrets
import subprocess
import tempfile
import time

from replay import docker, free_port, http_ok, port, post, wait

ROOT = Path(__file__).resolve().parents[2]
CORPUS = Path(__file__).resolve().parent / "tenants"
BIN = ROOT / "zig-out/bin"
TRACKED = "north.orders,north.order_line,south.orders,south.order_line"


def token(secret, subject, tenant=None):
    def part(value):
        return base64.urlsafe_b64encode(json.dumps(value).encode()).rstrip(b"=")

    claims = {"x-hasura-default-role": "seller", "x-hasura-allowed-roles": ["seller"]}
    if tenant:
        claims["x-hasura-tenant-id"] = tenant
    signed = part({"alg": "HS256", "typ": "JWT"}) + b"." + part({
        "iss": "corpus", "aud": "pg-gql", "sub": subject, "exp": int(time.time()) + 3600,
        "https://hasura.io/jwt/claims": claims})
    mac = base64.urlsafe_b64encode(hmac.new(secret.encode(), signed, hashlib.sha256).digest()).rstrip(b"=")
    return (signed + b"." + mac).decode()


def manifest(serves, contract=None, schemas=("north", "south")):
    return {
        "project": "corpus", "isolation": "schema", "serves": serves, "contract": contract,
        "tenants": [{"id": name, "target": "main", "epoch": 1, "schema": schema}
                    for name, schema in zip(("north", "south"), schemas)],
        "members": [{"issuer": "corpus", "subject": who, "tenant": tenant, "roles": ["seller"]}
                    for who, tenant in (("north-user", "north"), ("south-user", "south"))],
    }


def run(db, password, psql, cases, expected, stable_data):
    clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
    seed = (CORPUS / "seed.sql").read_text()
    psql("CREATE DATABASE stable")
    psql(seed, "-d", "stable")

    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)

        def write(name, value):
            path = directory / name
            path.write_text(value if isinstance(value, str) else json.dumps(value))
            return path

        secret = secrets.token_hex(32)
        base = dict(clean, PG_GQL_DB_PORT=port(db, 5432), PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="stable",
                    PG_GQL_ADMIN_SECRET=secrets.token_hex(32), PG_GQL_LISTEN_HOST="127.0.0.1",
                    PG_GQL_JWT_HS256_KEY=secret, PG_GQL_JWT_ISSUER="corpus", PG_GQL_JWT_AUDIENCE="pg-gql")

        def snapshot(database, name):
            path = directory / name
            subprocess.run([str(BIN / "pg-gql-server")], check=True, stderr=subprocess.DEVNULL, timeout=60,
                           env=dict(clean, PG_GQL_DB_PORT=base["PG_GQL_DB_PORT"], PG_GQL_DB_PASSWORD=password,
                                    PG_GQL_DB_NAME=database, PG_GQL_TRACKED_TABLES=TRACKED,
                                    PG_GQL_EXPORT_SCHEMA_FILE=str(path)))
            return path

        catalog = snapshot("stable", "catalog.json")

        def cli(*args, expect=0):
            done = subprocess.run([str(BIN / "pg-gql"), *map(str, args)], capture_output=True, text=True, timeout=60,
                                  env=dict(clean, PGPASSWORD=password))
            assert done.returncode == expect, (args, done.returncode, done.stdout[-3000:], done.stderr[-2000:])
            return json.loads(done.stdout)

        source = json.loads((CORPUS / "v2-metadata.json").read_text())
        source = source.get("metadata", source)
        names = json.loads((CORPUS / "names.json").read_text())
        native = directory / "metadata.json"
        report = cli("import", write("v2.json", source), catalog, native, "--names", CORPUS / "names.json")
        contract = report["contract"]
        logical = json.loads(native.read_text())
        assert logical["tables"] == ["order_line", "orders"] and [r["name"] for r in logical["roles"]] == ["seller"], logical
        assert "north" not in native.read_text() and "south" not in native.read_text()

        # G2.13: the same export converts to a project that stands alone, and
        # the v2 clients' own documents, patched, give the frozen v2 results.
        def documents(folder, wanted):
            for case in cases:
                if case["name"] in wanted:
                    path = directory / folder / case["tenant"] / (case["name"] + ".graphql")
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_text(case["v2"]["query"])
            return directory / folder

        data_cases = {c["name"] for c in cases if not c["stable"].get("refusal")}
        converted = directory / "converted"
        export = write("v2.json", source)
        report = cli("convert", export, catalog, converted, "--project", "corpus", "--isolation", "schema",
                     "--names", CORPUS / "names.json", "--clients", documents("clients", data_cases))
        assert report["ok"] and report["semantic_hash"] == contract, report["problems"]
        assert (converted / "project/metadata.json").read_text() == native.read_text()
        declared = json.loads((converted / "project/tenancy.json").read_text())
        assert declared["isolation"] == "schema" and declared["contract"] == contract
        # A project written by hand with the same declarations is the same project.
        fresh = cli("tenants", CORPUS / "fresh.json", catalog, converted / "project/tenancy.json")
        assert fresh["compatible"] and fresh["contract"] == contract, fresh

        def lock(database):
            where = write(f"targets-{database}.json", {"main": {
                "host": "127.0.0.1", "port": int(base["PG_GQL_DB_PORT"]), "user": "pggql", "database": database}})
            cli("setup", converted / "project/tenancy.json", where)

        # The operator adds who may call to the emitted declaration, nothing else.
        emitted, served = json.loads((converted / "project/tenancy.json").read_text()), manifest("north", contract)
        assert {key: served[key] for key in emitted} == emitted, (emitted, served)
        assert set(served) - set(emitted) == {"serves", "members"}, served

        lock("stable")

        def serve(tenant, pinned, schemas=("north", "south")):
            listen = free_port()
            path = write(f"tenancy-{tenant}.json", manifest(tenant, pinned, schemas))
            log = directory / f"{tenant}.log"
            with log.open("w") as sink:
                process = subprocess.Popen(
                    [str(BIN / "pg-gql-server")], stdout=subprocess.DEVNULL, stderr=sink,
                    env=dict(base, PG_GQL_LISTEN_PORT=listen, PG_GQL_METADATA_FILE=str(converted / "project/metadata.json"),
                             PG_GQL_TENANCY_PATH=str(path)))
            scope.callback(process.wait, timeout=10)
            scope.callback(process.terminate)
            url = "http://127.0.0.1:" + listen
            wait(lambda: process.poll() is not None or http_ok(url + "/readyz"), tenant)
            return (url if process.poll() is None else None), log

        urls = {tenant: serve(tenant, contract)[0] for tenant in ("north", "south")}
        assert all(urls.values()), [(directory / f"{t}.log").read_text() for t in urls]

        def ask(url, subject, request, claimed=None):
            body = {"query": request["query"]}
            if "variables" in request:
                body["variables"] = request["variables"]
            return post(url + "/v1/graphql", body, {"authorization": "Bearer " + token(secret, subject, claimed)})

        different, compared = [], 0
        for case in cases:
            stable, tenant = case["stable"], case["tenant"]
            refusal = stable.get("refusal")
            if refusal == "tenant_denied":
                # A member of one tenant, at the other's server or claiming it.
                other = "south" if tenant == "north" else "north"
                answers = [ask(urls[other], tenant + "-user", stable), ask(urls[tenant], tenant + "-user", stable, other)]
            elif refusal == "identity_without_membership":
                answers = [ask(url, "nobody", stable) for url in urls.values()]
            else:
                compared += 1
                patched = (converted / "clients" / tenant / (case["name"] + ".graphql")).read_text()
                sent = {"query": patched}
                if "variables" in case["v2"]:
                    sent["variables"] = case["v2"]["variables"]
                answer = ask(urls[tenant], tenant + "-user", sent)
                found = stable_data(None, answer["body"])
                if found != expected["cases"][case["name"]]["stable_data"]:
                    different.append((case["name"], answer["body"]))
                continue
            for answer in answers:
                assert answer["status"] == 403 and "tenant_denied" in json.dumps(answer["body"]), (case["name"], answer)
        assert not different, different
        for tenant in urls:
            rows = json.loads(psql(f"SELECT json_agg(o ORDER BY id) FROM {tenant}.orders o", "-t", "-A", "-d", "stable"))
            assert rows == expected["rows"][tenant], (tenant, rows)

        # Both tenants publish one schema, and none of the old names.
        introspection = {"query": "{ __schema { types { name fields { name } inputFields { name } } } }"}
        schemas = [json.dumps(ask(url, t + "-user", introspection)["body"], sort_keys=True) for t, url in urls.items()]
        assert schemas[0] == schemas[1] and "orders" in schemas[0], "tenant schemas differ"
        for old in ("north", "south", "s_", "northLine"):
            assert f'"{old}' not in schemas[0], old

        placed = cli("tenants", native, catalog, write("tenancy.json", manifest("north", contract)))
        assert placed["compatible"] and placed["contract"] == contract, placed

        refused = refusals(cli, write, directory, catalog, native, source, names, contract, psql, snapshot, serve, base, seed, lock)
    print(f"tenant migration passed: {compared} stable cases, {len(cases) - compared} identity refusals, {refused} incompatibilities")


def refusals(cli, write, directory, catalog, native, source, names, contract, psql, snapshot, serve, base, seed, lock):
    count = 0
    good = directory / "clients"

    def unconverted(metadata, clients, expected, *names_path):
        nonlocal count
        output = directory / f"unconverted{count}"
        report = cli("convert", write("broken.json", metadata), catalog, output, "--project", "corpus", "--isolation",
                     "schema", "--names", CORPUS / "names.json", "--clients", clients, expect=2)
        said = report["problems"] + [e["path"] + ": " + e["note"] for e in report["entries"] if e["class"] == "blocked"]
        assert not report["ok"] and any(expected in note for note in said) and not output.exists(), (expected, said)
        count += 1

    wildcard = copy.deepcopy(source)
    wildcard["sources"][0]["tables"][0]["select_permissions"][0]["permission"]["columns"] = "*"
    unconverted(wildcard, good, "wildcard columns")
    unconverted(dict(source, inherited_roles=[{"role_name": "boss", "role_set": ["north_seller", "south_seller"]}]),
                good, "inherited roles")
    templated = copy.deepcopy(source)
    templated["sources"][0]["tables"][0]["event_triggers"] = [{"name": "notify", "request_transform": {"body": "{{$body}}"}}]
    unconverted(templated, good, "event_triggers")
    partial = directory / "partial"
    (partial / "north").mkdir(parents=True)
    unconverted(source, partial, "missing client")
    (partial / "south").mkdir()
    # A directory nobody filled is a client nobody listed.
    unconverted(source, partial, "missing client: no documents")
    (partial / "north/gone.graphql").write_text("{ north_invoices { id } }")
    unconverted(source, partial, "no root field north_invoices")
    (partial / "north/gone.graphql").write_text("subscription { north_orders { id } }")
    unconverted(source, partial, "subscription operations are not provided")
    (partial / "north/gone.graphql").unlink()
    (partial / "north/client.ts").write_text("")
    unconverted(source, partial, "unaccounted client file")

    def blocked(metadata, mapping, expected_note):
        nonlocal count
        output = directory / "refused.json"
        report = cli("import", write("broken.json", metadata), catalog, output, "--names",
                     write("broken-names.json", mapping), expect=2)
        notes = [e["note"] for e in report["entries"] if e["class"] == "blocked"]
        assert any(expected_note in note for note in notes) and not output.exists(), (expected_note, notes)
        count += 1

    # A grant that differs between tenants would widen or narrow one of them.
    narrowed = copy.deepcopy(source)
    narrowed["sources"][1]["tables"][0]["select_permissions"][0]["permission"]["columns"] = ["id", "sku"]
    narrowed["sources"][1]["tables"][0]["update_permissions"] = []
    blocked(narrowed, names, "differ from the first tenant's")
    # Two tables under one public name.
    doubled = copy.deepcopy(names)
    doubled["tenants"][0]["collections"] = {"northLine": "orders"}
    blocked(source, doubled, "DuplicateCollectionName")
    unsafe = copy.deepcopy(names)
    unsafe["tenants"][1]["schema"] = "pg_catalog"
    blocked(source, unsafe, "not a safe schema name")
    unmapped = copy.deepcopy(names)
    unmapped["tenants"][1]["roles"] = {}
    blocked(source, unmapped, "the role has no stable name")

    # A tenant whose database drifted never serves the shared contract.
    for database, change, problem in (
            ("wrong_type", "ALTER TABLE south.orders ALTER COLUMN quantity TYPE bigint", "IncompatibleTenant"),
            ("no_constraint", "ALTER TABLE south.order_line DROP CONSTRAINT order_line_order_id_fkey", "IncompatibleTenant")):
        psql(f"CREATE DATABASE {database}")
        psql(seed, "-d", database)
        psql(change, "-d", database)
        lock(database)
        placed = cli("tenants", native, snapshot(database, database + ".json"),
                     write("tenancy.json", manifest("north", contract)), expect=2)
        states = {t["id"]: t["problem"] for t in placed["tenants"]}
        assert states == {"north": None, "south": problem}, (database, states)
        previous, base["PG_GQL_DB_NAME"] = base["PG_GQL_DB_NAME"], database
        url, log = serve("south", contract)
        base["PG_GQL_DB_NAME"] = previous
        assert url is None and problem in log.read_text(), (database, log.read_text())
        count += 1

    url, log = serve("south", contract, ('north', 'south"; DROP SCHEMA north'))
    assert url is None and "InvalidTenancyManifest" in log.read_text(), log.read_text()
    return count + 1
