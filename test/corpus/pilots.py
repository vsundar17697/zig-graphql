"""The pilot corpus (G0.06): Hasura's Todo example and UW Flow, rebuilt from their
pinned sources on Hasura v2.50.3 over PostgreSQL 16, with what a migration has
to reproduce saved beside the tests: each role's schema, the applications' own
GraphQL operations and what they returned for signed synthetic users, and the
rows left behind.

    git clone and checkout nothing: fetch each source at its pinned commit into
    <sources>/learn-graphql and <sources>/uwflow, then

    python3 test/corpus/pilots.py --sources zig-out/pilots [--update] [--only todo]

Without --update the run is compared with the saved corpus and any drift fails.
Sources are data: nothing in them is run, only read.
"""
import argparse
import base64
import contextlib
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
for directory in ("test", "test/replay"):
    sys.path.insert(0, str(ROOT / directory))
import replay  # noqa: E402

import yaml  # noqa: E402

PINS = {
    "todo": {"repo": "learn-graphql", "commit": "da7eeb06af650ff47f525d8d68f1e1f17cf23298",
             "project": "tutorials/frontend/nextjs", "hasura": "hasura", "operations": "tutorials/frontend/nextjs/app-final"},
    "uwflow": {"repo": "uwflow", "commit": "fa9f11d1ea3a1af49f2902e188dd76f3fbaee0ce",
               "project": "", "hasura": "hasura", "operations": "frontend/src"},
}
CLAIMS = "https://hasura.io/jwt/claims"
TIMESTAMP = re.compile(r"^\d{4}-\d\d-\d\d[T ]\d\d:\d\d:\d\d(\.\d+)?(Z|[+-]\d\d(:?\d\d)?)?$")
INTROSPECTION = """query { __schema { queryType { name } mutationType { name } subscriptionType { name }
  types { kind name fields(includeDeprecated: true) { name args { name type { ...T } } type { ...T } }
          inputFields { name type { ...T } } enumValues { name } possibleTypes { name } } } }
fragment T on __Type { kind name ofType { kind name ofType { kind name ofType { kind name ofType { kind name ofType { kind name } } } } } }"""


def load_yaml(path):
    """A file of the CLI's metadata directory. A string `!include <file>` is the file beside it."""
    path = Path(path)
    with open(path) as handle:
        return resolve(yaml.safe_load(handle), path.parent)


def resolve(node, base):
    if isinstance(node, str) and node.startswith("!include "):
        return load_yaml(base / node[len("!include "):].strip())
    if isinstance(node, list):
        return [resolve(v, base) for v in node]
    if isinstance(node, dict):
        return {k: resolve(v, base) for k, v in node.items()}
    return node


def metadata_from_directory(directory):
    """What `hasura metadata apply` would send: the directory's files as one document."""
    d = Path(directory)
    document = {"version": load_yaml(d / "version.yaml")["version"]}
    document["sources"] = load_yaml(d / "databases/databases.yaml")
    for name in ("allow_list", "cron_triggers", "inherited_roles", "query_collections", "remote_schemas", "rest_endpoints"):
        if (d / f"{name}.yaml").exists():
            document[name] = load_yaml(d / f"{name}.yaml")
    actions = load_yaml(d / "actions.yaml")
    document["actions"] = actions.get("actions", [])
    document["custom_types"] = actions.get("custom_types", {})
    for name in ("api_limits", "network", "graphql_schema_introspection", "metrics_config", "opentelemetry", "backend_configs"):
        if (d / f"{name}.yaml").exists():
            value = load_yaml(d / f"{name}.yaml")
            if value:
                document[name] = value
    return document


def roles_in(metadata):
    found = set()

    def walk(node):
        if isinstance(node, dict):
            if isinstance(node.get("role"), str):
                found.add(node["role"])
            for value in node.values():
                walk(value)
        elif isinstance(node, list):
            for value in node:
                walk(value)
    walk(metadata)
    return sorted(found)


def normalize(value):
    """Timestamps differ between runs; nothing else may."""
    if isinstance(value, dict):
        return {k: normalize(v) for k, v in value.items()}
    if isinstance(value, list):
        return [normalize(v) for v in value]
    if isinstance(value, str) and TIMESTAMP.match(value):
        return "<timestamp>"
    return value


def type_text(t):
    if t["kind"] == "NON_NULL":
        return type_text(t["ofType"]) + "!"
    if t["kind"] == "LIST":
        return "[" + type_text(t["ofType"]) + "]"
    return t["name"]


def summarize(introspection):
    schema = introspection["data"]["__schema"]
    types = {}
    for t in schema["types"]:
        if t["name"].startswith("__"):
            continue
        entry = {"kind": t["kind"]}
        if t["fields"]:
            entry["fields"] = {f["name"]: "(" + ", ".join(f"{a['name']}: {type_text(a['type'])}" for a in f["args"]) + ") " + type_text(f["type"])
                               for f in t["fields"]}
        if t["inputFields"]:
            entry["inputs"] = {f["name"]: type_text(f["type"]) for f in t["inputFields"]}
        if t["enumValues"]:
            entry["values"] = sorted(v["name"] for v in t["enumValues"])
        types[t["name"]] = entry
    roots = {kind: (schema[key] or {}).get("name") for kind, key in
             (("query", "queryType"), ("mutation", "mutationType"), ("subscription", "subscriptionType"))}
    return {"roots": roots, "types": types}


def dump(value):
    return json.dumps(value, indent=1, sort_keys=True) + "\n"


def dump_schema(summary):
    """One type to a line, so a changed type is one changed line."""
    lines = ['{"roots": ' + json.dumps(summary["roots"], sort_keys=True) + ',', ' "types": {']
    names = sorted(summary["types"])
    for n, name in enumerate(names):
        lines.append(f'  {json.dumps(name)}: {json.dumps(summary["types"][name], sort_keys=True)}' + ("," if n + 1 < len(names) else ""))
    lines += [" }", "}"]
    return "\n".join(lines) + "\n"


def sign(secret, user, role, allowed, lifetime=3600, **claims):
    def part(value):
        return base64.urlsafe_b64encode(json.dumps(value, separators=(",", ":")).encode()).rstrip(b"=").decode()
    now = int(time.time())
    body = {"sub": str(user), "iat": now, "exp": now + lifetime,
            CLAIMS: {"x-hasura-default-role": role, "x-hasura-allowed-roles": allowed, "x-hasura-user-id": str(user), **claims}}
    signing = part({"alg": "HS256", "typ": "JWT"}) + "." + part(body)
    signature = hmac.new(secret.encode(), signing.encode(), hashlib.sha256).digest()
    return signing + "." + base64.urlsafe_b64encode(signature).rstrip(b"=").decode()


# ---- operations out of the applications' own source ---------------------------------------------

def read_documents(pilot, source):
    """Every GraphQL document the application sends, with the fragments it names."""
    base = source / PINS[pilot]["operations"]
    files = sorted(p for p in base.rglob("*") if p.suffix in (".js", ".jsx", ".ts", ".tsx")
                   and "node_modules" not in p.parts and ".next" not in p.parts)
    fragments = {}
    for path in files:
        text = path.read_text()
        for holder in re.finditer(r"(?:const|let)\s+(\w+)\s*=\s*\{(.*?)\n\};", text, re.S):
            for key, body in re.findall(r"(\w+):\s*gql`(.*?)`", holder.group(2), re.S):
                fragments[(path, holder.group(1), key)] = body
    named = {}
    for path in files:
        for name, body in re.findall(r"const\s+(\w+)\s*=\s*gql`(\s*fragment\b.*?)`", path.read_text(), re.S):
            named[name] = body
    documents = {}
    for path in files:
        text = path.read_text()
        imports = {name: base_dir(base, path, target) for name, target in
                   re.findall(r"import\s+(\w+)\s+from\s+['\"]([^'\"]+)['\"]", text)}
        for body in re.findall(r"(?<![\w.])gql`(.*?)`", text, re.S):
            if re.match(r"\s*fragment\b", body) and "${" not in body:
                continue
            used = []

            def expand(match):
                holder, key = match.group(1), match.group(2)
                target = imports.get(holder)
                found = next((v for (p, h, k), v in fragments.items() if k == key and (target is None or p.with_suffix("") == target)), None)
                if found is not None and found not in used:
                    used.append(found)
                return ""
            main = re.sub(r"\$\{(\w+)\.(\w+)\}", expand, body)

            def expand_named(match):
                found = named.get(match.group(1))
                if found is not None and found not in used:
                    used.append(found)
                return ""
            main = re.sub(r"\$\{(\w+)\}", expand_named, main)
            name = re.search(r"\b(query|mutation|subscription)\s+(\w+)", main)
            if not name:
                name = re.search(r"\b(query|mutation|subscription)\b", main)
                label = f"{path.stem}_{name.group(1)}" if name else None
            else:
                label = name.group(2)
            if label is None:
                continue
            seen, parts = set(), [main.strip()]
            for fragment in used:
                if fragment not in seen:
                    seen.add(fragment)
                    parts.append(fragment.strip())
            # A fragment may name others; add what is missing until nothing is.
            document = "\n\n".join(parts)
            for _ in range(8):
                missing = [n for n in set(re.findall(r"\.\.\.(\w+)", document)) if not re.search(rf"fragment {n}\b", document)]
                extra = [v for (p, h, k), v in fragments.items() for n in missing if re.search(rf"fragment {n}\b", v)]
                if not extra:
                    break
                document += "\n\n" + "\n\n".join(dict.fromkeys(e.strip() for e in extra))
            documents[label] = {"kind": re.match(r"\s*(\w+)", main).group(1), "text": re.sub(r"[ \t]+\n", "\n", document) + "\n",
                                "from": str(path.relative_to(source))}
    return documents


def base_dir(base, path, target):
    """The file an import names, without its extension."""
    if target.startswith("."):
        return (path.parent / target).resolve()
    return (base / target).resolve()


# ---- the engines --------------------------------------------------------------------------------

def build(pilot, source, scope):
    pin = PINS[pilot]
    repository = source / pin["repo"]
    head = subprocess.run(["git", "-C", str(repository), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    assert head == pin["commit"], f"{pilot}: {repository} is at {head or 'nothing'}, not {pin['commit']}"
    project = repository / pin["project"] / pin["hasura"]
    case = HERE / "pilots" / pilot
    scenario = json.loads((case / "scenario.json").read_text())
    seed = (case / "seed.sql").read_text()
    metadata = metadata_from_directory(project / "metadata")
    documents = read_documents(pilot, repository)
    secret = secrets.token_hex(32)
    key = secrets.token_hex(16)

    net = "pggql-pilot-" + secrets.token_hex(4)
    replay.docker("network", "create", net)
    scope.callback(replay.docker, "network", "rm", net)

    def start(*args):
        cid = replay.docker("run", "-d", "--network", net, *args)
        scope.callback(replay.docker, "rm", "-f", "-v", cid)
        return cid
    db = start("--network-alias", "fixture", "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + key, replay.POSTGRES)
    replay.wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0,
                "database")
    psql_base = ["docker", "exec", "-i", db, "psql", "-qAt", "-v", "ON_ERROR_STOP=1", "-U", "pggql", "-d"]

    def psql(database, sql, check=True):
        done = subprocess.run([*psql_base, database], input=sql, capture_output=True, text=True, timeout=300)
        if check:
            assert done.returncode == 0, (sql[:300], done.stderr[-1500:])
        return done

    replay.wait(lambda: subprocess.run([*psql_base, "postgres", "-c", "CREATE DATABASE hge"], capture_output=True).returncode == 0,
                "database ready")
    psql("postgres", "CREATE DATABASE app")

    def migrations():
        found = []
        for d in (project / "migrations/default").iterdir():
            if (d / "up.sql").exists():
                found.append((int(d.name.split("_")[0]), d))
            elif d.name.endswith(".up.sql"):
                found.append((int(d.name.split("_")[0]), d))
        return [d for _, d in sorted(found)]

    def run_sql(item, direction):
        path = item / f"{direction}.sql" if item.is_dir() else item.with_name(item.name.replace(".up.sql", f".{direction}.sql"))
        psql("app", path.read_text())

    for item in migrations():
        run_sql(item, "up")

    flags = {"HASURA_GRAPHQL_ENABLE_TELEMETRY": "false", "HASURA_GRAPHQL_ADMIN_SECRET": key,
             "HASURA_GRAPHQL_DATABASE_URL": f"postgres://pggql:{key}@fixture:5432/app",
             "HASURA_GRAPHQL_METADATA_DATABASE_URL": f"postgres://pggql:{key}@fixture:5432/hge",
             "HASURA_GRAPHQL_JWT_SECRET": json.dumps({"type": "HS256", "key": secret, "claims_namespace": CLAIMS}),
             "HASURA_GRAPHQL_UNAUTHORIZED_ROLE": "anonymous", "HASURA_GRAPHQL_DEV_MODE": "true"}
    # The metadata names its database by an environment variable of its own choosing.
    for name in sorted(set(re.findall(r"'from_env': '(\w+)'", repr(metadata)))):
        flags[name] = flags["HASURA_GRAPHQL_DATABASE_URL"]
    hge = start("-p", "127.0.0.1::8080", *[i for k, v in flags.items() for i in ("-e", f"{k}={v}")], replay.HASURA)
    url = "http://127.0.0.1:" + replay.port(hge, 8080)
    replay.wait(lambda: replay.http_ok(url + "/healthz"), "Hasura")

    def admin(body):
        answer = replay.post(url + "/v1/metadata", body, {"x-hasura-admin-secret": key})
        assert answer["status"] == 200, answer
        return answer["body"]

    def load_metadata():
        admin({"type": "replace_metadata", "version": 2, "args": {"allow_inconsistent_metadata": False, "metadata": metadata}})
        consistent = admin({"type": "get_inconsistent_metadata", "args": {}})
        assert consistent["is_consistent"], consistent
    load_metadata()
    psql("app", seed)

    identities = scenario["identities"]
    roles = sorted(set(roles_in(metadata)) | {"admin"})

    def headers_for(who, role=None, **more):
        if who is None:
            return {"x-hasura-role": "anonymous"}
        identity = identities[who]
        if more.get("admin"):
            return {"x-hasura-admin-secret": key}
        lifetime = -60 if more.get("expired") else 3600
        token = sign(secret, identity["id"], identity["role"], identity.get("allowed", [identity["role"]]), lifetime)
        if more.get("tampered"):
            token = token[:-4] + ("AAAA" if not token.endswith("AAAA") else "BBBB")
        headers = {"authorization": "Bearer " + token}
        if role:
            headers["x-hasura-role"] = role
        return headers

    def graphql(text, variables, headers):
        body = {"query": text}
        if variables is not None:
            body["variables"] = variables
        return replay.post(url + "/v1/graphql", body, headers)

    artifacts = {}
    for role in roles:
        who = next((n for n, i in identities.items() if i["role"] == role), None)
        if role == "admin":
            headers = {"x-hasura-admin-secret": key}
        elif role == "anonymous":
            headers = {"x-hasura-role": "anonymous"}
        else:
            headers = headers_for(who)
        answer = graphql(INTROSPECTION, None, headers)
        assert answer["status"] == 200 and "errors" not in answer["body"], (role, answer["body"])
        artifacts[f"roles/{role}.schema.json"] = dump_schema(summarize(answer["body"]))

    # What each step of the application's use of the API returned.
    results = {}
    for step in scenario["steps"]:
        text = documents[step["op"]]["text"] if "op" in step else step["query"]
        how = {k: step[k] for k in ("expired", "tampered", "admin") if step.get(k)}
        headers = headers_for(step.get("as"), step.get("role"), **how)
        answer = graphql(text, step.get("variables"), headers)
        body = normalize(answer["body"])
        failed = answer["status"] != 200 or "errors" in body
        assert failed == (step["expect"] == "error"), (step["id"], answer)
        if step.get("sql"):
            body = {"response": body, "after": json.loads(psql("app", step["sql"]).stdout.strip() or "null")}
        results[step["id"]] = {"status": answer["status"], "body": body}
    artifacts["results.json"] = dump(results)

    # A migration rolled down and up over data keeps it, and the metadata stays consistent.
    roundtrip = scenario.get("roundtrip")
    if roundtrip:
        item = next(m for m in migrations() if roundtrip["migration"] in m.name)

        def snapshot():
            rows = {t: psql("app", sql).stdout for t, sql in roundtrip["rows"].items()}
            answers = {}
            for step_id in roundtrip["replay"]:
                step = next(x for x in scenario["steps"] if x["id"] == step_id)
                text = documents[step["op"]]["text"] if "op" in step else step["query"]
                how = {k: step[k] for k in ("expired", "tampered", "admin") if step.get(k)}
                answers[step_id] = normalize(graphql(text, step.get("variables"), headers_for(step.get("as"), step.get("role"), **how))["body"])
            return rows, answers
        psql("app", ";\n".join(roundtrip.get("prepare", [])) + ";" if roundtrip.get("prepare") else "SELECT 1")
        before = snapshot()
        run_sql(item, "down")
        if roundtrip.get("metadata_breaks_without_it"):
            broken = admin({"type": "replace_metadata", "version": 2, "args": {"allow_inconsistent_metadata": True, "metadata": metadata}})
            assert admin({"type": "get_inconsistent_metadata", "args": {}})["is_consistent"] is False, broken
        run_sql(item, "up")
        load_metadata()
        after = snapshot()
        for part, label in ((0, "rows"), (1, "answers")):
            for name in before[part]:
                assert before[part][name] == after[part][name], (
                    f"{item.name} rolled down and up changed {label} {name}:\n  before {str(before[part][name])[:600]}\n  after  {str(after[part][name])[:600]}")
        artifacts["roundtrip.json"] = dump({"migration": item.name, "rows_before_and_after_equal": True, "replayed": roundtrip["replay"]})

    final = {}
    for table in scenario["tables"]:
        order = table["order"]
        final[table["name"]] = normalize(json.loads(psql("app", f"SELECT coalesce(jsonb_agg(to_jsonb(t) ORDER BY {order}), '[]') "
                                                                f"FROM {table['name']} t").stdout))
    artifacts["final_rows.json"] = dump(final)
    for name, doc in sorted(documents.items()):
        artifacts[f"operations/{name}.graphql"] = f"# {doc['from']}\n" + doc["text"]
    excluded = {e["op"]: e["why"] for e in scenario.get("excluded", [])}
    for name in excluded:
        assert documents[name]["kind"] == "subscription", name
    covered = {s["op"] for s in scenario["steps"] if "op" in s}
    uncovered = sorted(set(documents) - covered - set(excluded))
    assert not uncovered, f"operations the scenario does not run or exclude: {uncovered}"
    artifacts["operations.json"] = dump({n: {"kind": d["kind"], "from": d["from"],
                                             "run": n in covered, **({"excluded": excluded[n]} if n in excluded else {})}
                                         for n, d in sorted(documents.items())})
    artifacts["manifest.json"] = dump({
        "source": {"repository": pin["repo"], "commit": pin["commit"]}, "postgres": replay.POSTGRES, "hasura": replay.HASURA,
        "roles": roles, "inputs": {"seed.sql": hashlib.sha256(seed.encode()).hexdigest(),
                                   "scenario.json": hashlib.sha256((case / "scenario.json").read_bytes()).hexdigest()},
        "timestamps": "normalized to <timestamp>"})

    # Hidden fields stay hidden, and no identity is anyone's.
    for hidden in scenario.get("hidden", []):
        summary = json.loads(artifacts[f"roles/{hidden['role']}.schema.json"])
        assert hidden["field"] not in summary["types"].get(hidden["type"], {}).get("fields", {}), hidden
        assert hidden["field"] in json.loads(artifacts["roles/admin.schema.json"])["types"][hidden["type"]]["fields"], hidden
    for path in (case / "seed.sql", case / "scenario.json"):
        for address in re.findall(r"[\w.+-]+@[\w-]+\.[\w.]+", path.read_text()):
            assert address.endswith("@example.test"), (path.name, address)
    return artifacts


def main():
    arguments = argparse.ArgumentParser()
    arguments.add_argument("--sources", required=True)
    arguments.add_argument("--update", action="store_true")
    arguments.add_argument("--only", choices=sorted(PINS))
    given = arguments.parse_args()
    source = Path(given.sources).resolve()
    drift = []
    for pilot in sorted(PINS):
        if given.only and pilot != given.only:
            continue
        with contextlib.ExitStack() as scope:
            artifacts = build(pilot, source, scope)
        saved = HERE / "pilots" / pilot / "saved"
        for name, text in sorted(artifacts.items()):
            path = saved / name
            if given.update:
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text)
            elif not path.exists() or path.read_text() != text.replace(replay.POSTGRES, replay.PINNED_POSTGRES):
                drift.append(f"{pilot}/{name}")
        if given.update:
            keep = set(artifacts)
            for path in sorted(saved.rglob("*")):
                if path.is_file() and str(path.relative_to(saved)) not in keep:
                    path.unlink()
        print(f"{pilot}: {len(artifacts)} files {'saved' if given.update else 'compared'}")
    assert not drift, "drift from the saved corpus: " + ", ".join(drift)
    print("pilot corpus passed")


if __name__ == "__main__":
    main()
