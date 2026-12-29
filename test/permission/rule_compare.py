"""Every operator v2 takes in a permission rule, on a column of every type,
against values, a session variable and another column: to read rows, to choose
those an update may change, and to check those it has changed. Then what a permission
presets a column of each type to, and each way v2 has of writing a rule.

v2 is given every rule there could be, and says which it does not take. pg-gql's
metadata is what its importer makes of v2's, so the importer must refuse the
same rules and keep the meaning of every other.

    zig build && python3 test/permission/rule_compare.py [--report]
"""
from concurrent.futures import ThreadPoolExecutor
import copy
import itertools
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "test/query"), str(ROOT / "test/replay")]
import replay  # noqa: E402
from engines import Engines, for_v2, named, same  # noqa: E402
from type_compare import KEYS, ROWS, SEED, TYPES, json_text, operands, stored, text  # noqa: E402

LISTED = ("_in", "_nin", "_has_keys_any", "_has_keys_all", "_ancestor_any", "_descendant_any", "_matches_any")
OPERATORS = """_eq _neq _gt _gte _lt _lte _is_null _cast
  _like _nlike _ilike _nilike _similar _nsimilar _regex _nregex _iregex _niregex
  _contains _contained_in _has_key _jsonb_path_exists _jsonb_path_match
  _ancestor _descendant _matches _matches_fulltext""".split() + list(LISTED)
COLUMNS = ("_ceq", "_cneq", "_cgt", "_cgte", "_clt", "_clte")
SESSION, OTHER = "X-Hasura-Value", "X-Hasura-Other"

# `thing` is read by a rule and checked by it, `other` changed by it, and `made` filled by presets.
BASE = for_v2({"version": 1, "tables": ["thing", "other", "made"], "relationships": [
    {"source": "other", "name": "twin", "target": "thing", "kind": "object", "columns": [{"source": "twin_id", "target": "id"}]},
    {"source": "other", "name": "thing_by_twin_id", "target": "thing", "kind": "array", "columns": [{"source": "id", "target": "twin_id"}]},
]}, KEYS)
# Beside each column another of its type, with the row's own value in every third row and the next row's in the rest.
BESIDE = {f"{column}_b": column for column in TYPES}
SEED += ("ALTER TABLE thing " + ", ".join(f"ADD {name} {TYPES[column][0]}" for name, column in BESIDE.items()) + ", ADD note int;"
         "UPDATE thing SET " + ", ".join(f"{name} = next.{column}" for name, column in BESIDE.items())
         + f" FROM thing AS next WHERE next.id = CASE WHEN thing.id % 3 = 0 THEN thing.id ELSE thing.id % {ROWS} + 1 END;"
         "CREATE TABLE other AS TABLE thing; ALTER TABLE other ADD PRIMARY KEY (id);"
         "CREATE TABLE made AS TABLE thing WITH NO DATA; ALTER TABLE made ADD PRIMARY KEY (id);")

THING = {"_table": named("thing")}
# Each way of writing a rule: the rule, and what the session holds.
WAYS = {
    "every row": ({}, {}),
    "a column with no operator": ({"i4": {}}, {}),
    "not a column with no operator": ({"_not": {"i4": {}}}, {}),
    "not nothing": ({"_not": {}}, {}),
    "any of none": ({"_or": []}, {}),
    "all of none": ({"_and": []}, {}),
    "a value by itself": ({"i4": 0}, {}),
    "null by itself": ({"i4": None}, {}),
    "a session variable by itself": ({"tx": SESSION}, {SESSION: "Ann"}),
    "a session variable in capitals": ({"tx": {"_eq": SESSION.upper()}}, {SESSION: "Ann"}),
    "v1's name for the user": ({"tx": {"_eq": "REQ_USER_ID"}}, {"X-Hasura-User-Id": "Ann"}),
    "a session variable nobody sent": ({"tx": {"_neq": SESSION}}, {}),
    "$ for _": ({"$or": [{"i4": {"$eq": 0}}, {"$and": [{"i4": {"$ne": 0}}, {"$not": {"i4": {"$gt": 0}}}]}]}, {}),
    "$like": ({"tx": {"$ilike": "a%"}}, {}),
    "$exists": ({"$exists": {**THING, "_where": {"i4": {"$in": [0]}}}}, {}),
    "_ne": ({"i4": {"_ne": 0}}, {}),
    "equal to null": ({"i4": {"_eq": None}}, {}),
    "not equal to null": ({"i4": {"_neq": None}}, {}),
    "not equal to null, never null": ({"id": {"_neq": None}}, {}),
    "a check that is null": ({"i4": {"_neq": None}, "tx": {}}, {}),
    "a related row is null": ({"_not": {"twin": {"i4": {"_eq": None}}}}, {}),
    "a number as text": ({"i4": {"_in": ["0", -1]}, "f8": {"_gt": "0.05"}}, {}),
    "a boolean as text": ({"b": {"_eq": "t"}}, {}),
    "a session variable's name in a list": ({"_not": {"tx": {"_in": [SESSION, "Ann"]}}}, {SESSION: "ann"}),
    "a session variable's name in JSON": ({"_not": {"jb": {"_contains": {"a": SESSION}}}}, {SESSION: "x"}),
    "two operators": ({"i4": {"_gt": -5, "_lt": 5}}, {}),
    "two columns": ({"i4": {"_gt": -5}, "tx": {"_is_null": False}}, {}),
    "a related row": ({"twin": {}}, {}),
    "no related row": ({"_not": {"thing_by_twin_id": {}}}, {}),
    "a related row like this": ({"twin": {"tx": {"_like": SESSION}}}, {SESSION: "%n%"}),
    "a related row's related row": ({"thing_by_twin_id": {"twin": {"_or": [{"i4": 0}, {"b": True}]}}}, {}),
    "any row at all": ({"_exists": {**THING, "_where": {"jb": {"_has_key": SESSION}}}}, {SESSION: "a"}),
    "any row, and it is not there": ({"_exists": {**THING, "_where": {"jb": {"_has_key": SESSION}}}}, {SESSION: "nope"}),
    "a row of a table it does not read": ({"_exists": {"_table": named("made"), "_where": {}}}, {}),
    "$ for _, of columns": ({"$or": [{"i4": {"$ceq": ["i4_b"]}}, {"i4": {"$cgt": ["$", "i4_b"]}}, {"tx": {"$cne": "tx_b"}}]}, {}),
    "_cne": ({"i4": {"_cne": "i4_b"}}, {}),
    "not another column": ({"_not": {"i4": {"_ceq": "i4_b"}}}, {}),
    "a column and a value": ({"i4": {"_cneq": "i4_b", "_gt": -5}}, {}),
    "a column with itself": ({"i4": {"_ceq": "i4"}}, {}),
    "a column of a related row's own": ({"twin": {"i4": {"_cneq": "i4_b"}}}, {}),
    "the first row's column, two rows on": ({"twin": {"thing_by_twin_id": {"id": {"_cneq": ["$", "id"]}, "i4": {"_cneq": ["$", "i4_b"]}}}}, {}),
    "the first row's column, in any row": ({"_exists": {**THING, "_where": {"twin": {"tx": {"_ceq": ["$", "tx_b"]}}}}}, {}),
}
# To v2, comparing with null is true or null, so as a check it refuses nothing. These are only filters.
FILTERS = ("null by itself", "equal to null", "not equal to null")
# What v2 takes and pg-gql's importer does not, and why. An array of arrays has no
# element to compare with, so v2 fails on those of a session at each request.
REFUSED = {f"{column}.{operator}.session": "a session variable cannot hold a list of these, name one for each"
           for column, (kind, _) in TYPES.items() if kind.endswith("[]") for operator in ("_in", "_nin")}
REFUSED |= dict.fromkeys(("not equal to null, never null", "a check that is null"),
                         "in v2, comparing with null decides nothing here; use _is_null")


def permission(role, body):
    return {"role": role, "permission": body}


def tables_of(metadata):
    return metadata["sources"][0]["tables"]


def ruled(rules):
    """v2's metadata with a role for each rule, named for it."""
    out = copy.deepcopy(BASE)
    thing, other, _ = tables_of(out)
    for table in thing, other:
        table["update_permissions"] = []
    for role, rule in rules.items():
        thing["select_permissions"].append(permission(role, {"columns": ["id"], "filter": rule, "allow_aggregations": True}))
        thing["update_permissions"].append(permission(role, {"columns": ["note"], "filter": {}, "check": None if role in FILTERS else rule}))
        other["select_permissions"].append(permission(role, {"columns": ["id"], "filter": {}}))
        other["update_permissions"].append(permission(role, {"columns": ["note"], "filter": rule, "check": None}))
    return out


def preset(presets):
    """The same with a role for each column and what a new row and a changed one hold there."""
    out = copy.deepcopy(BASE)
    made = tables_of(out)[2]
    made["insert_permissions"], made["update_permissions"] = [], []
    for role, (column, first, second) in presets.items():
        made["select_permissions"].append(permission(role, {"columns": ["id", column], "filter": {}}))
        made["insert_permissions"].append(permission(role, {"columns": ["id"], "check": {}, "set": {column: first}}))
        made["update_permissions"].append(permission(role, {"columns": ["note"], "filter": {}, "check": None, "set": {column: second}}))
    return out


def merged(*parts):
    """One document of the roles of several."""
    out = copy.deepcopy(BASE)
    for part in parts:
        for table, more in zip(tables_of(out), tables_of(part)):
            for key in more:
                if key.endswith("_permissions"):
                    table.setdefault(key, []).extend(more[key])
    return out


def tried(column, operator):
    """What the operator is tried with, as in type_compare.py."""
    if operator in COLUMNS:
        return [f"{column}_b"]
    values = operands(column, operator, "[" if operator in LISTED else "")
    if operator == "_cast":  # In a rule a type has PostgreSQL's name.
        return [{"text": value["String"]} for value in values]
    return [values[1], values[3]] if len(values) == 5 else values


def each(column, operator, value):
    """A list as v2 can be asked for it, or None. v2 fails on a list of arrays or of
    jsonb, and misses a text that needs quoting in one."""
    if operator not in ("_in", "_nin") or not (TYPES[column][0] in ("text", "jsonb") or TYPES[column][0].endswith("[]")):
        return None
    return {"_or": [{column: {"_eq": item}} for item in value]} if operator == "_in" else {"_and": [{column: {"_neq": item}} for item in value]}


def sent(column, operator, value):
    """How a session holds the value, or None where a header cannot."""
    if operator == "_cast":
        value = "%A%"
    json_value = TYPES[column][0] == "jsonb" and operator in ("_eq", "_neq", "_gt", "_gte", "_lt", "_lte", "_contains", "_contained_in")
    if TYPES[column][0] == "jsonb" and operator in ("_in", "_nin"):
        value = [json_text(item) for item in value]
    header = json_text(value) if json_value else text(value)
    return None if "\n" in header or not header else header.encode().decode("latin-1")


READ = """{ thing(order_by: {id: asc}) { id twin { id } thing_by_twin_id(order_by: {id: asc}) { id } }
  thing_aggregate { aggregate { count } } }"""
WRITE = """mutation($in: Int!, $out: Int!) {
  admitted: update_other(where: {id: {_eq: $in}}, _set: {note: 1}) { affected_rows returning { id } }
  hidden: update_other(where: {id: {_eq: $out}}, _set: {note: 1}) { affected_rows }
  checked: update_thing(where: {id: {_eq: $in}}, _set: {note: 1}) { affected_rows } }"""
BREAK = "mutation($out: Int!) { update_thing(where: {id: {_eq: $out}}, _set: {note: 1}) { affected_rows } }"


def named_in(rule):
    """The columns that a rule names."""
    if isinstance(rule, list):
        return {column for item in rule for column in named_in(item)}
    if isinstance(rule, dict):
        return {key for key in rule if key in TYPES}.union(*map(named_in, rule.values()))
    return {rule} & BESIDE.keys() if isinstance(rule, str) else set()


def null(column, row):
    if column in BESIDE:
        column, row = BESIDE[column], row if row % 3 == 0 else row % ROWS + 1
    return stored(column, row) == "NULL"


def words(answer):
    """What an answer refuses with. The SQLSTATE is said here alone."""
    return answer["errors"][0]["message"].partition(": SQLSTATE")[0] if "errors" in answer else None


def main():
    every = {f"{column}.{operator}": {column: {operator: tried(column, operator)[0]}} for column in TYPES for operator in (*OPERATORS, *COLUMNS)}
    presets = {}
    for column, (_, values) in TYPES.items():
        presets |= {f"{column}.preset.{index}": (column, values[index], values[index + 1]) for index in range(0, 4, 2)}
        presets |= {f"{column}.preset.null": (column, None, None), f"{column}.preset.session": (column, SESSION, OTHER)}
    rules, instead, refused, noted, cases, exports = {}, {}, {}, set(), [], []

    def configure(_, admin):
        def load(metadata):
            """The roles that v2 does not take, with why."""
            answer = admin({"type": "replace_metadata", "version": 2, "args": {"allow_inconsistent_metadata": True, "metadata": metadata}})
            exports.append({"version": 3, **admin({"type": "export_metadata", "version": 2, "args": {}})["metadata"]})
            return {one["definition"]["role"]: one["reason"] for one in answer.get("inconsistent_objects", [])}

        refused.update(load(ruled(every)))
        for role in every.keys() - refused.keys():
            column, operator = role.split(".")
            for index, value in enumerate(tried(column, operator)):
                rules[f"{role}.{index}"] = {column: {operator: value}}
                if (rule := each(column, operator, value)) is not None:
                    instead[f"{role}.{index}"] = rule
                cases.append((f"{role}.{index}", {}))
            if operator in COLUMNS:  # The first row's, from a related row or from any.
                far = {column: {operator: ["$", f"{column}_b"]}}
                rules[f"{role}.far"] = {"twin": far} if operator in ("_ceq", "_cgt", "_clte") else {"_exists": {**THING, "_where": far}}
                cases.append((f"{role}.far", {}))
            if operator == "_is_null" or operator in COLUMNS:
                continue
            rules[f"{role}.session"] = {column: {operator: {"text": {"_ilike": SESSION}} if operator == "_cast" else SESSION}}
            for value in operands(column, operator, "[" if operator in LISTED else ""):
                if (header := sent(column, operator, value)) is not None:
                    cases.append((f"{role}.session", {SESSION: header}))
        for role, (rule, session) in WAYS.items():
            rules[role] = rule
            cases.append((role, session))
        assert not (wrong := load(merged(ruled(rules), preset(presets)))), wrong
        # What v2 serves has the other way of saying it.
        assert not (wrong := load(merged(ruled(rules | instead), preset(presets)))), wrong

    def prepare(_, environment):
        with tempfile.TemporaryDirectory() as directory:
            source, catalog, native = (Path(directory) / name for name in ("v2.json", "catalog.json", "native.json"))
            subprocess.run([str(ROOT / "zig-out/bin/pg-gql-server")], check=True, timeout=60, stderr=subprocess.DEVNULL,
                           env=dict(environment, PG_GQL_EXPORT_SCHEMA_FILE=str(catalog)))

            def imported(metadata):
                """The rules that the importer refuses, by role, with why."""
                source.write_text(json.dumps(metadata))
                done = subprocess.run([str(ROOT / "zig-out/bin/pg-gql"), "import", str(source), str(catalog), str(native)],
                                      capture_output=True, text=True, timeout=120)
                blocked = {}
                noted.clear()
                for entry in json.loads(done.stdout)["entries"]:
                    if found := re.match(r"sources\[0\]\.tables\[(\d+)\]\.(\w+)\[(\d+)\]\.permission\.", entry["path"]):
                        table, kind, index = found.groups()
                        role = tables_of(metadata)[int(table)][kind][int(index)]["role"]
                        if entry["class"] == "blocked":
                            blocked[role] = entry["note"]
                        elif "v2 also writes a row" in entry["note"]:
                            noted.add(role)
                assert (done.returncode == 0) == (not blocked), (done.returncode, done.stderr[-2000:])
                return blocked

            ours = imported(exports[0])
            assert ours.keys() == refused.keys(), {"only v2 refuses": {role: refused[role] for role in refused.keys() - ours.keys()},
                                                   "only pg-gql refuses": {role: ours[role] for role in ours.keys() - refused.keys()}}
            print(f"{len(every)} pairs of a type and an operator: {len(refused)} refused by both")
            whole = exports[1]
            assert (ours := imported(whole)) == REFUSED, ours
            for table in tables_of(whole):
                for key in table:
                    if key.endswith("_permissions"):
                        table[key] = [one for one in table[key] if one["role"] not in REFUSED]
            assert not imported(whole)
            return json.loads(native.read_text())

    def observe(urls, key, _):
        engines, numbers, passed = Engines(urls, key), itertools.count(1), []

        def differences(role, session):
            """Every request of a role that the two answer differently, and how many v2 refuses."""
            headers, found, failed = {"x-hasura-role": role, **session}, [], []

            def ask(query, variables=None):
                v2, ours = engines.ask(query, variables, headers)
                # A check that compares with null is neither true nor false. v2 lets the
                # row pass, as a CHECK of PostgreSQL does. pg-gql does not, as a policy of
                # PostgreSQL does not, and the importer has said so of this one.
                if query == BREAK and role in noted and "errors" not in v2 and "errors" in ours:
                    passed.append(role)
                elif words(v2) != words(ours) or not words(v2) and not same(v2, ours):
                    found.append((role, session, query, variables, v2, ours))
                elif words(v2):
                    failed.append(role)
                return v2.get("data")

            if role in presets:
                row = {"id": next(numbers)}
                column = presets[role][0]
                ask("mutation($id: Int!) { insert_made_one(object: {id: $id}) { %s } }" % column, row)
                ask("mutation($id: Int!) { update_made(where: {id: {_eq: $id}}, _set: {note: 1}) { returning { %s } } }" % column, row)
            elif read := ask(READ):
                rows = [row["id"] for row in read["thing"]]
                hidden = [row for row in range(1, ROWS + 1) if row not in rows]
                if rows:
                    ask(WRITE, {"in": rows[-1], "out": hidden[0] if hidden else 0})
                # One row that the rule finds false, and one where it may be null.
                undecided = {row for row in hidden if any(null(column, row) for column in named_in(rules[role]))}
                for some in undecided, set(hidden) - undecided:
                    if some:
                        ask(BREAK, {"out": max(some)})
            return found, failed

        for role, (column, first, _) in presets.items():
            if first == SESSION:
                held = [sent(column, "_eq", value) for value in TYPES[column][1]]
                held = [value for value in held if value is not None]
                cases.extend((role, {SESSION: one, OTHER: two}) for one, two in zip(held, held[1:]))
            else:
                cases.append((role, {}))
        asked = [case for case in cases if case[0] not in REFUSED]
        with ThreadPoolExecutor(8) as pool:
            results = list(pool.map(lambda case: differences(*case), asked))
        differ = [one for found, _ in results for one in found]
        failed = sum(len(refused) for _, refused in results)
        for role, session, query, variables, v2, ours in differ if "--report" in sys.argv else differ[:40]:
            print(f"DIFFERS {role} {session}\n  {query} {json.dumps(variables)}\n  v2   {json.dumps(v2)[:400]}\n  ours {json.dumps(ours)[:400]}")
        print(f"{len(rules)} rules and {len(presets)} presets, {len(asked)} sessions: {len(differ)} answers differ, {failed} refused by both. "
              f"v2 alone wrote {len(passed)} rows whose check is null, by {len(set(passed))} of the {len(noted)} rules the importer notes")
        assert not differ or "--report" in sys.argv, sorted({role for role, *_ in differ})

    replay.run_engines([], {}, SEED, configure, prepare, observe=observe)


if __name__ == "__main__":
    main()
