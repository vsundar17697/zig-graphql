"""The two-tenant migration corpus (G0.10).

A Hasura v2 project exposes two tenants under different names. `cases.json`
pairs each v2 request with the request the migrated project must accept, where
both tenants use the same names. The v2 responses, the data the stable request
must return for that tenant, and the final rows are frozen in `expected.json`
and reproduced against the pinned engine.

Then `tenants_stable.py` migrates the project and runs the stable requests
against pg-gql, one server per tenant (G2.10). Run `zig build` first.

  python3 test/corpus/tenants.py            verify
  python3 test/corpus/tenants.py --record   rewrite expected.json, then review it
"""
import contextlib
import hashlib
import json
from pathlib import Path
import secrets
import subprocess
import sys
import uuid

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "replay"))
from replay import FLAGS, HASURA, PINNED_POSTGRES, POSTGRES, docker, http_ok, port, post, wait  # noqa: E402
import tenants_stable  # noqa: E402

CORPUS = HERE / "tenants"
TENANTS = ("north", "south")


def stable_data(tenant, body):
    """A v2 response's data under the stable names: no namespace, no prefix."""
    data = dict(body.get("data") or {})
    data.update(data.pop("south", None) or {})
    renamed = {}
    for key, value in data.items():
        key = key.replace(f"{tenant}_", "") if tenant else key
        renamed["order_line" if key == "northLine" else key] = value
    return renamed


def run(cases, metadata, seed, migrated):
    key = secrets.token_hex(32)
    with contextlib.ExitStack() as scope:
        net = "pg-gql-corpus-" + uuid.uuid4().hex
        docker("network", "create", net)
        scope.callback(docker, "network", "rm", net)

        def start(*args):
            cid = docker("run", "-d", "--network", net, *args)
            scope.callback(docker, "rm", "-f", "-v", cid)
            return cid

        db = start("--network-alias", "fixture", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                   "-e", "POSTGRES_PASSWORD=" + key, POSTGRES)
        wait(lambda: subprocess.run(
            ["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]
        ).returncode == 0, "database startup")

        def psql(sql, *flags):
            return subprocess.run(
                ["docker", "exec", "-i", db, "psql", "-q", "-v", "ON_ERROR_STOP=1",
                 "-U", "pggql", "-d", "pggql", *flags],
                input=sql, text=True, check=True, capture_output=True, timeout=60).stdout

        psql(seed)
        env = dict(FLAGS, HASURA_GRAPHQL_ADMIN_SECRET=key,
                   HASURA_GRAPHQL_DATABASE_URL=f"postgres://pggql:{key}@fixture:5432/pggql")
        hge = start("-p", "127.0.0.1::8080",
                    *[item for k, v in env.items() for item in ("-e", f"{k}={v}")], HASURA)
        url = "http://127.0.0.1:" + port(hge, 8080)
        wait(lambda: http_ok(url + "/healthz"), "Hasura startup")
        applied = post(url + "/v1/metadata", {"type": "replace_metadata", "args": {
            "allow_inconsistent_metadata": False, "metadata": metadata}},
            {"x-hasura-admin-secret": key})
        if applied["status"] != 200 or applied["body"].get("is_consistent") is False:
            raise RuntimeError(f"Hasura metadata rejected: {applied}")

        observed = {}
        for case in cases:
            request = case["v2"]
            body = {"query": request["query"]}
            if "variables" in request:
                body["variables"] = request["variables"]
            response = post(url + "/v1/graphql", body,
                            {"x-hasura-admin-secret": key, "x-hasura-role": request["role"]})
            entry = {"v2": response}
            if "refusal" not in case["stable"]:
                entry["stable_data"] = stable_data(case["tenant"], response["body"])
            observed[case["name"]] = entry
        rows = {tenant: json.loads(psql(
            f"SELECT json_agg(o ORDER BY id) FROM {tenant}.orders o", "-t", "-A")) for tenant in TENANTS}
        migrated(db, key, psql)
        return {"cases": observed, "rows": rows}


def main():
    record = sys.argv[1:] == ["--record"]
    if sys.argv[1:] and not record:
        sys.exit(__doc__)
    texts = {name: (CORPUS / name).read_text() for name in ("seed.sql", "v2-metadata.json", "cases.json")}
    cases = json.loads(texts["cases.json"])
    frozen_path = CORPUS / "expected.json"
    observed = run(cases, json.loads(texts["v2-metadata.json"]), texts["seed.sql"], lambda db, key, psql:
                   tenants_stable.run(db, key, psql, cases, json.loads(frozen_path.read_text()), stable_data))
    observed["inputs"] = {"postgres": POSTGRES, "hasura": HASURA, "flags": FLAGS,
                          "sha256": {k: hashlib.sha256(v.encode()).hexdigest() for k, v in texts.items()}}
    expected = CORPUS / "expected.json"
    if record:
        expected.write_text(json.dumps(observed, indent=1, sort_keys=True) + "\n")
        print(f"recorded {len(observed['cases'])} cases")
        return
    frozen = json.loads(expected.read_text())
    drift = [name for name, result in observed["cases"].items() if frozen["cases"].get(name) != result]
    unpin = lambda inputs: {k: v for k, v in inputs.items() if k != "postgres" or POSTGRES == PINNED_POSTGRES}
    drift += [part for part in ("rows", "inputs") if (unpin(frozen[part]) if part == "inputs" else frozen[part]) != (unpin(observed[part]) if part == "inputs" else observed[part])]
    if drift or set(frozen["cases"]) != set(observed["cases"]):
        sys.exit(f"tenant corpus drifted: {', '.join(drift) or 'case list'}")
    print(f"tenant corpus passed: {len(observed['cases'])} cases")


if __name__ == "__main__":
    main()
