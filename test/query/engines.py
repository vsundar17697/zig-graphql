"""What the query suites share: one description of a database given to both
engines, and one way to ask both the same thing and compare."""
from concurrent.futures import ThreadPoolExecutor
import json
import math
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
import replay  # noqa: E402


class Name(str):
    """A GraphQL name, such as `asc` or a column: written without quotes."""


def literal(value):
    """A value as it is written inside a GraphQL document."""
    if isinstance(value, Name):
        return str(value)
    if isinstance(value, dict):
        return "{" + ", ".join(f"{key}: {literal(item)}" for key, item in value.items()) + "}"
    if isinstance(value, (list, tuple)):
        return "[" + ", ".join(map(literal, value)) + "]"
    return json.dumps(value, ensure_ascii=False)


def named(table):
    schema, _, name = table.rpartition(".")
    return {"schema": schema or "public", "name": name}


def for_v2(metadata, keys):
    """The same metadata as v2 takes it. `keys` are the foreign keys, which
    pg-gql finds by itself: (table, columns, target, its columns, the name of the
    object relationship, the name of the array one)."""
    def manual(target, pairs):
        return {"manual_configuration": {"remote_table": named(target), "column_mapping": dict(pairs)}}

    def predicate(value):
        if isinstance(value, dict):
            return value["session"] if set(value) == {"session"} else {k: predicate(v) for k, v in value.items()}
        return [predicate(item) for item in value] if isinstance(value, list) else value

    by_collection = {name.replace(".", "_"): name for name in metadata["tables"]}
    tables = {name: {"table": named(name), "object_relationships": [], "array_relationships": [],
                     "select_permissions": []} for name in metadata["tables"]}
    for table, columns, target, targets, forward, reverse in keys:
        tables[table]["object_relationships"].append({"name": forward, "using": manual(target, zip(columns, targets))})
        tables[target]["array_relationships"].append({"name": reverse, "using": manual(table, zip(targets, columns))})
    for one in metadata.get("relationships", []):
        pairs = [(pair["source"], pair["target"]) for pair in one["columns"]]
        tables[by_collection[one["source"]]][one["kind"] + "_relationships"].append(
            {"name": one["name"], "using": manual(by_collection[one["target"]], pairs)})
    for role in metadata.get("roles", []):
        for grant in role["select"]:
            tables[by_collection[grant["collection"]]]["select_permissions"].append({"role": role["name"], "permission": {
                "columns": grant["columns"], "filter": predicate(grant.get("predicate", {})),
                "allow_aggregations": grant.get("allow_aggregates", False),
                **({"limit": grant["limit"]} if "limit" in grant else {})}})
    return {"version": 3, "sources": [{
        "name": "default", "kind": "postgres", "tables": list(tables.values()),
        "configuration": {"connection_info": {"database_url": {"from_env": "HASURA_GRAPHQL_DATABASE_URL"}}}}]}


def same(v2, ours):
    """Whether two answers are one. pg-gql gives a `numeric` as a string, which
    keeps its digits, and floats summed in another order may end differently. The
    rows a write returns are in no order."""
    if isinstance(v2, dict):
        return isinstance(ours, dict) and list(v2) == list(ours) and all(
            same(sorted(v2[key], key=json.dumps), sorted(ours[key], key=json.dumps)) if key == "returning" else same(v2[key], ours[key])
            for key in v2)
    if isinstance(v2, list):
        return isinstance(ours, list) and len(v2) == len(ours) and all(map(same, v2, ours))
    if type(v2) in (int, float) and type(ours) is str:
        try:
            ours = type(v2)(ours) if type(v2) is float or ours.lstrip("-").isdigit() else float(ours)
        except ValueError:
            return False
    if type(v2) is float or type(ours) is float:
        return type(ours) in (int, float) and type(v2) in (int, float) and math.isclose(v2, ours, rel_tol=1e-9)
    return type(v2) is type(ours) and v2 == ours


class Engines:
    def __init__(self, urls, key):
        self.urls, self.key = urls, key

    def ask(self, query, variables=None, headers=None):
        """What v2 and pg-gql answer."""
        body = {"query": query, **({"variables": variables} if variables is not None else {})}
        return [replay.post(self.urls[engine] + "/v1/graphql", body, {"x-hasura-admin-secret": self.key, **(headers or {})})["body"]
                for engine in ("hge", "zig")]

    def compare(self, cases, different=()):
        """Asks both every case, eight at once, but those of one `lane` in turn.
        Those that differ on purpose are in `different`, with what pg-gql answers.
        Where v2 cannot answer a query, a case has another in `v2` that means the
        same."""
        def answer(case):
            v2, ours = self.ask(case["query"], case.get("variables"), case.get("headers"))
            return self.ask(case["v2"])[0] if "v2" in case else v2, ours

        lanes = {}
        for case in cases:
            lanes.setdefault(case.get("lane", case["name"]), []).append(case)
        cases = [case for lane in lanes.values() for case in lane]
        with ThreadPoolExecutor(8) as pool:
            answers = [one for lane in pool.map(lambda lane: list(map(answer, lane)), lanes.values()) for one in lane]
        differ, refused, codes = [], [], []
        for case, (v2, ours) in zip(cases, answers):
            if case["name"] in different:
                assert not same(v2, ours) and different[case["name"]] == ours, (case["name"], v2, ours)
            elif "errors" in v2 and "errors" in ours:
                refused.append((case["name"], v2["errors"][0], ours["errors"][0]))
            elif not same(v2, ours):
                differ.append((case, v2, ours))
        for case, v2, ours in differ if "--report" in sys.argv else differ[:40]:
            print(f"DIFFERS {case['name']}\n  {case['query']} {json.dumps(case.get('variables', ''))}"
                  f"\n  v2   {json.dumps(v2)[:500]}\n  ours {json.dumps(ours)[:500]}")
        if "--report" in sys.argv:
            for name, v2, ours in refused:
                print(f"refused {name}\n  v2   {json.dumps(v2)[:300]}\n  ours {json.dumps(ours)[:300]}")
        print(f"{len(cases)} cases: {len(cases) - len(refused) - len(differ) - len(different)} agree, "
              f"{len(refused)} refused by both, {len(different)} differ on purpose, {len(differ)} differ")
        return differ


def run(metadata, keys, seed, observe):
    """`observe(engines)` with both serving `seed`."""
    replay.run_engines(
        [], metadata, seed, configure=lambda metadata, admin: admin({"type": "replace_metadata", "args": for_v2(metadata, keys)}),
        observe=lambda urls, key, psql: observe(Engines(urls, key)))
