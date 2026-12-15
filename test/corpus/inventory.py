#!/usr/bin/env python3
"""Client inventory of the two pilots (G0.09), held to their pinned sources.

    python3 test/corpus/inventory.py --sources zig-out/pilots [--update]

pilots/inventory.json names every file that reaches the API, what it is and what
the cutover does to it. This fails when the sources hold a file that is not
there, when a file's marks change, when metadata gains a feature that serves
clients, when a role has no saved schema, and when a request written outside the
application's own documents is not run by the scenario. --update rewrites the
marks and leaves what was written by hand; a new file stays unclassified, which
fails. Nothing here reads production traffic: see "unknown".
"""
import argparse
import json
from pathlib import Path
import re
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from pilots import PINS, load_yaml  # noqa: E402

CASES = Path(__file__).resolve().parent / "pilots"
MARKS = {
    "graphql-url": r"v1(alpha1)?/graphql|GRAPHQL_ENDPOINT|://[^\s\"'`]*/graphql\b|[\"'`](/\w+)*/graphql[\"'`?]|\}/graphql\b"
                   r"|\bgraphql:\s*v1|location\s+[^\n{]*graphql",
    "url-from-environment": r"process\.env\.\w*(GRAPHQL|BACKEND)\w*|\$\{__ENV\.DOMAIN\}/graphql",
    "relay": r"v1beta1/relay|react-relay|relay-runtime|relayStylePagination",
    "rest": r"/api/rest",
    "engine-api": r"v[12]/query|v1/metadata|v[12]_query|v1_metadata",
    "socket": r"wss?://|subscriptions-transport-ws|graphql-ws|WebSocketLink|SubscriptionClient",
    "admin-secret": r"(?i)x-hasura-admin-secret|admin[_-]secret",
    "token": r"hasura\.io/jwt/claims|GRAPHQL_JWT|x-hasura-default-role",
    "engine-tooling": r"hasura/graphql-engine|\bhasura (console|migrate|metadata|deploy)|cli-migrations",
    "database-driver": r"github\.com/jackc/pgx|github\.com/lib/pq|\bpsycopg",
}
# Documentation and locks name endpoints without calling them.
SKIPPED = re.compile(r"\.(md|mdx|lock|png|jpe?g|svg|ico)$|package-lock\.json$|go\.sum$|(^|/)(tutorial-site|\.agents)/")
CLASSES = {"client", "client-address", "token-issuer", "proxy", "operator", "configuration", "database-writer"}
# Metadata that serves clients by another door than the tracked tables.
FEATURES = ("actions", "allow_list", "cron_triggers", "inherited_roles", "query_collections", "remote_schemas",
            "rest_endpoints")


def tracked(repository, under):
    listed = subprocess.run(["git", "-C", str(repository), "ls-files", under or "."], check=True,
                            capture_output=True, text=True).stdout.splitlines()
    for name in listed:
        if SKIPPED.search(name):
            continue
        try:
            yield name, (repository / name).read_text(encoding="utf-8")
        except (UnicodeDecodeError, FileNotFoundError, IsADirectoryError):
            continue


def squash(text):
    return " ".join(text.split())


def feature_count(value):
    if isinstance(value, dict) and "actions" in value:
        value = value["actions"]
    return len(value or [])


def inspect(pilot, repository, recorded):
    pin = PINS[pilot]
    scenario = json.loads((CASES / pilot / "scenario.json").read_text())
    run = {squash(step["query"]) for step in scenario["steps"] if "query" in step}
    files, problems = {}, []
    for name, text in tracked(repository, pin["project"]):
        # A driver is looked for where dependencies are declared: one writer outside the API per module.
        marks = [mark for mark, pattern in MARKS.items() if re.search(pattern, text)
                 and (mark != "database-driver" or re.search(r"(^|/)(go\.mod|requirements[^/]*\.txt|pyproject\.toml|package\.json)$", name))]
        if marks:
            old = recorded.get("files", {}).get(name, {})
            files[name] = {"marks": marks, "class": old.get("class", "unclassified"), "cutover": old.get("cutover", "")}
        # The application's documents are accounted for by pilots.py; these are the others.
        if name.endswith((".js", ".jsx", ".ts", ".tsx", ".py")) and not name.startswith(pin["operations"] + "/"):
            for document in re.findall(r"`(\s*(?:query|mutation)\b[^`]*\{[^`]*)`", text):
                if squash(document) not in run:
                    problems.append(f"{name}: a request the scenario does not run: {squash(document)[:80]}")
    metadata = repository / pin["project"] / pin["hasura"] / "metadata"
    features = {f: feature_count(load_yaml(metadata / f"{f}.yaml")) for f in FEATURES if (metadata / f"{f}.yaml").exists()}
    roles = sorted(p.name.split(".")[0] for p in (CASES / pilot / "saved/roles").glob("*.schema.json"))
    named = {"admin"}
    for path in (metadata / "databases").rglob("*.yaml"):
        named.update(re.findall(r"^\s*-?\s*role:\s*[\"']?(\w+)", path.read_text(), re.M))
    if named - set(roles):
        problems.append(f"roles without a saved schema: {sorted(named - set(roles))}")
    return {"files": files, "features": features, "roles": roles, "unknown": recorded.get("unknown", [])}, problems


def main():
    arguments = argparse.ArgumentParser()
    arguments.add_argument("--sources", required=True)
    arguments.add_argument("--update", action="store_true")
    given = arguments.parse_args()
    path = CASES / "inventory.json"
    recorded = json.loads(path.read_text()) if path.exists() else {}
    found, problems = {}, []
    for pilot, pin in PINS.items():
        repository = Path(given.sources).resolve() / pin["repo"]
        head = subprocess.run(["git", "-C", str(repository), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
        assert head == pin["commit"], f"{repository} is at {head or 'nothing'}, not {pin['commit']}"
        found[pilot], wrong = inspect(pilot, repository, recorded.get(pilot, {}))
        problems += [f"{pilot}: {w}" for w in wrong]
    if given.update:
        path.write_text(json.dumps(found, indent=1, sort_keys=True) + "\n")
    elif found != recorded:
        for pilot, now in found.items():
            old = recorded.get(pilot, {})
            for part in now:
                if now[part] != old.get(part):
                    changed = sorted(set(now[part]) ^ set(old.get(part) or [])) or part
                    problems.append(f"{pilot}: {part} differs from inventory.json: {changed}")
    for pilot, now in found.items():
        for name, entry in now["files"].items():
            if entry["class"] not in CLASSES or not entry["cutover"]:
                problems.append(f"{pilot}: {name} is not classified ({', '.join(entry['marks'])})")
        if not now["unknown"]:
            problems.append(f"{pilot}: what the inventory cannot see is not written down")
    if problems:
        sys.exit("\n".join(["client inventory failed:"] + problems))
    for pilot, now in found.items():
        flagged = sorted(name for name, entry in now["files"].items() if {"relay", "socket"} & set(entry["marks"]))
        print(f"{pilot}: {len(now['files'])} files reach the API, roles {', '.join(now['roles'])}, "
              f"relay or socket use: {', '.join(flagged) or 'none'}, {len(now['unknown'])} known unknowns")
    print("client inventory passed")


if __name__ == "__main__":
    main()
