"""Differential replay of pinned requests against Hasura v2 and pg-gql (G0.05).

Every response (HTTP status, media type, body) from BOTH engines must equal
expected.json, and so must the inputs that produced them (image digests, seed
SQL, permissions, flags, cases). Differences between the engines are allowed
only because they are written down there; any new drift fails the run.

  python3 test/replay/replay.py            verify (run `zig build` first)
  python3 test/replay/replay.py --record   rewrite expected.json, then review it
"""
import contextlib
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import uuid

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / "test"))
from bind import bind  # noqa: E402
EXPECTED = HERE / "expected.json"
# All on PostgreSQL 16. The variables name other images, to run the suites on another version.
PINNED_POSTGRES = "postgres@sha256:fe03a7605299a34ddf5e4f285dff78c3d7190a576b3c6b46f2fcff69f4bffd54"
POSTGRES = os.environ.get("PG_GQL_TEST_POSTGRES", PINNED_POSTGRES)
# PostGIS 3.4, of which there is an amd64 build only: a Mac runs it emulated.
POSTGIS = os.environ.get("PG_GQL_TEST_POSTGIS", "postgis/postgis@sha256:44126d872ac91993766c341e369c539e8196614321765d36a6f1bab0419a5fa5")
PGVECTOR = os.environ.get("PG_GQL_TEST_PGVECTOR", "pgvector/pgvector@sha256:e6d8e5e37ceb25639628e11ca011b90ff6f2b7beb9c2698b2575f3b0038a4c30")
HASURA = "hasura/graphql-engine@sha256:521ace33b50ce9e65e7dc28e2c3311ae75ab8889c514510c647d486243ee0168"
FLAGS = {"HASURA_GRAPHQL_ENABLE_TELEMETRY": "false"}


def docker(*args, **kwargs):
    return subprocess.check_output(["docker", *args], text=True, timeout=600, **kwargs).strip()


def port(container, internal):
    return docker("port", container, f"{internal}/tcp").splitlines()[0].split(":")[-1]


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return str(sock.getsockname()[1])


def wait(check, what):
    for _ in range(240):
        if check():
            return
        time.sleep(0.25)
    raise RuntimeError(f"{what} timed out")


def http_ok(url):
    try:
        with urllib.request.urlopen(url, timeout=1) as response:
            return response.status == 200
    except OSError:
        return False


def post(url, body, headers):
    request = urllib.request.Request(
        url, json.dumps(body).encode(), {"Content-Type": "application/json", **headers})
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            status, media, raw = response.status, response.headers.get_content_type(), response.read()
    except urllib.error.HTTPError as error:
        with error:
            status, media, raw = error.code, error.headers.get_content_type(), error.read()
    try:
        parsed = json.loads(raw)
    except ValueError:
        parsed = raw.decode(errors="replace")
    return {"status": status, "media": media, "body": parsed}


def canonical(value):
    """Sort every list: for introspection and for SQL results with no ORDER BY."""
    if isinstance(value, dict):
        return {key: canonical(item) for key, item in value.items()}
    if isinstance(value, list):
        return sorted((canonical(item) for item in value), key=lambda i: json.dumps(i, sort_keys=True))
    return value


def permissions_to_hasura(metadata, admin):
    for table in metadata["tables"]:
        admin({"type": "pg_track_table", "args": {
            "source": "default", "table": {"schema": "public", "name": table}}})
    # pg-gql derives this relationship from the foreign key; v2 must be told.
    admin({"type": "pg_create_object_relationship", "args": {
        "source": "default", "table": {"schema": "public", "name": "album"},
        "name": "artist", "using": {"foreign_key_constraint_on": "artist_id"}}})
    for role in metadata["roles"]:
        for grant in role["select"]:
            owner = grant.get("owner")
            admin({"type": "pg_create_select_permission", "args": {
                "source": "default",
                "table": {"schema": "public", "name": grant["collection"]},
                "role": role["name"],
                "permission": {
                    "columns": grant["columns"],
                    "filter": {owner["column"]: {"_eq": owner["claim"]}} if owner else {},
                    "allow_aggregations": grant.get("allow_aggregates", False)}}})


def run_engines(cases, metadata, seed, configure=None, prepare=None, login="pggql", server=None, observe=None,
                hasura=None, network=None):
    """`configure(metadata, admin)` gives v2 what pg-gql reads from `metadata`.
    `prepare(admin, environment)` instead returns that metadata, made from what
    v2 holds; the environment reaches pg-gql's database. Another `login`, a role
    the seed creates, is what both engines read and write as. `server` is more
    environment for pg-gql's and `hasura` for v2's, which joins `network` if one is
    given, to reach a provider there. `observe(urls, key, psql)` is called at the end,
    with a URL and a database for each engine."""
    key = secrets.token_hex(32)
    with contextlib.ExitStack() as scope:
        net = network or "pg-gql-replay-" + uuid.uuid4().hex
        if not network:
            docker("network", "create", net)
            scope.callback(docker, "network", "rm", net)

        def start(*args):
            cid = docker("run", "-d", "--network", net, *args)
            scope.callback(docker, "rm", "-f", "-v", cid)
            return cid

        db = start("--network-alias", "fixture", "-p", "127.0.0.1::5432",
                   "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + key, POSTGRES)
        wait(lambda: subprocess.run(
            ["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]
        ).returncode == 0, "database startup")

        def psql(database, sql, *flags):
            return subprocess.run(
                ["docker", "exec", "-i", db, "psql", "-q", "-v", "ON_ERROR_STOP=1",
                 "-U", "pggql", "-d", database, *flags],
                input=sql, text=True, check=True, stdout=subprocess.PIPE, timeout=60).stdout

        # One database per engine: writes and generated IDs never cross over.
        for database in ("hge", "zig"):
            psql("pggql", f"CREATE DATABASE {database}")
            psql(database, seed)
        bind("zig", "127.0.0.1", port(db, 5432), "pggql", key)
        if login != "pggql":
            psql("pggql", f"ALTER ROLE {login} LOGIN PASSWORD '{key}'")

        env_flags = dict(FLAGS, HASURA_GRAPHQL_ADMIN_SECRET=key,
                         HASURA_GRAPHQL_DATABASE_URL=f"postgres://{login}:{key}@fixture:5432/hge",
                         HASURA_GRAPHQL_METADATA_DATABASE_URL=f"postgres://pggql:{key}@fixture:5432/hge", **(hasura or {}))
        for name in re.findall(r"'from_env': '(\w+)'", repr(metadata)):  # its own name for its database
            env_flags[name] = env_flags["HASURA_GRAPHQL_DATABASE_URL"]
        # So v2 can reach a hook beside this script, on Linux as on Docker Desktop.
        hge = start("-p", "127.0.0.1::8080", "--add-host", "host.docker.internal:host-gateway",
                    *[item for k, v in env_flags.items() for item in ("-e", f"{k}={v}")], HASURA)
        hasura_url = "http://127.0.0.1:" + port(hge, 8080)
        wait(lambda: http_ok(hasura_url + "/healthz"), "Hasura startup")

        def admin(body):
            response = post(hasura_url + "/v1/metadata", body, {"x-hasura-admin-secret": key})
            if response["status"] != 200:
                raise RuntimeError(f"Hasura metadata rejected: {response}")
            return response["body"]

        (configure or permissions_to_hasura)(metadata, admin)
        if prepare:
            clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
            metadata = prepare(admin, dict(clean, PG_GQL_DB_PORT=port(db, 5432), PG_GQL_DB_PASSWORD=key,
                                           PG_GQL_DB_NAME="zig", PG_GQL_DB_USER=login, PG_GQL_ADMIN_SECRET=key))

        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as handle:
            json.dump(metadata, handle)
        scope.callback(os.unlink, handle.name)
        zig_port = free_port()
        env = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        process = subprocess.Popen([str(ROOT / "zig-out/bin/pg-gql-server")], env=dict(
            env, PG_GQL_DB_PORT=port(db, 5432), PG_GQL_DB_PASSWORD=key, PG_GQL_DB_NAME="zig", PG_GQL_DB_USER=login,
            PG_GQL_ADMIN_SECRET=key, PG_GQL_METADATA_FILE=handle.name,
            PG_GQL_LISTEN_HOST="127.0.0.1", PG_GQL_LISTEN_PORT=zig_port, **(server or {})),
            stdout=subprocess.DEVNULL, stderr=sys.stderr)
        scope.callback(process.wait, timeout=10)
        scope.callback(process.terminate)
        zig_url = "http://127.0.0.1:" + zig_port
        wait(lambda: process.poll() is not None or http_ok(zig_url + "/readyz"), "pg-gql startup")
        if process.poll() is not None:
            raise RuntimeError(f"pg-gql did not start: it exited with {process.returncode}, for the reason above")

        observed = {}
        for case in cases:
            headers = {"x-hasura-admin-secret": key, **case.get("headers", {})}
            body = {"query": case["query"]}
            if "variables" in case:
                body["variables"] = case["variables"]
            results = {}
            for engine, url in (("hasura", hasura_url), ("zig", zig_url)):
                response = post(url + "/v1/graphql", body, headers)
                if case.get("unordered"):
                    response["body"] = canonical(response["body"])
                results[engine] = response
            observed[case["name"]] = dict(match=results["hasura"] == results["zig"], **results)
        if observe:
            observe({"hge": hasura_url, "zig": zig_url}, key, psql)
        return observed


def main():
    record = sys.argv[1:] == ["--record"]
    if sys.argv[1:] and not record:
        sys.exit(__doc__)
    cases_text = (HERE / "cases.json").read_text()
    metadata_text = (HERE / "metadata.json").read_text()
    seed = (ROOT / "test/fixtures/seed.sql").read_text()
    inputs = {
        "postgres": POSTGRES, "hasura": HASURA, "flags": FLAGS,
        "sha256": {name: hashlib.sha256(text.encode()).hexdigest() for name, text in
                   (("seed.sql", seed), ("metadata.json", metadata_text), ("cases.json", cases_text))},
    }
    observed = run_engines(json.loads(cases_text), json.loads(metadata_text), seed)
    matched = sum(result["match"] for result in observed.values())
    summary = f"{matched} match, {len(observed) - matched} known differences"

    if record:
        EXPECTED.write_text(json.dumps(
            {"inputs": inputs, "cases": observed}, indent=1, sort_keys=True) + "\n")
        print(f"recorded {len(observed)} cases: {summary}")
        return
    expected = json.loads(EXPECTED.read_text())
    drift = [f"input {key}" for key in inputs if inputs[key] != expected["inputs"].get(key)
             and not (key == "postgres" and POSTGRES != PINNED_POSTGRES)]  # another image is compared, not refused
    for name in sorted(set(observed) | set(expected["cases"])):
        want, got = expected["cases"].get(name), observed.get(name)
        if want != got:
            drift.append(f"case {name}")
            print(f"DRIFT {name}\n  expected {json.dumps(want)}\n  observed {json.dumps(got)}")
    if drift:
        sys.exit("replay failed: " + ", ".join(drift))
    print(f"replay passed: {summary}")


if __name__ == "__main__":
    main()
