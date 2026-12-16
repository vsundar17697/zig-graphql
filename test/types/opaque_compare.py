"""Composite, range and extension types (A6), compared with v2 2.50.3: each is
an opaque scalar, read as JSON and written as PostgreSQL's text for it.

    zig build && python3 test/types/opaque_compare.py
"""
import json
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
import replay  # noqa: E402

SEED = r"""
CREATE EXTENSION cube;
CREATE SCHEMA geo;
CREATE TYPE geo.spot AS (x int, y int);
CREATE TYPE geo.span AS RANGE (subtype = int4);
CREATE TYPE pair AS (a int, b text);
CREATE DOMAIN home AS pair;
CREATE TABLE thing (id int PRIMARY KEY, p pair, many pair[], lives home, spot geo.spot, span geo.span, box cube);
INSERT INTO thing VALUES (1, (3, 'a b'), ARRAY[(5, 'c,"d')::pair], (7, NULL), (1, 2), '[1,5)', '(1,2),(3,4)');
INSERT INTO thing VALUES (2, (1, 'z'), '{}', NULL, NULL, NULL, '5');
"""


def case(name, query, variables=None, role=None):
    out = {"name": name, "query": query, "headers": {"x-hasura-role": role} if role else {}}
    if variables is not None:
        out["variables"] = variables
    return out


SHAPE = "{ name type { kind name ofType { kind name ofType { name } } } }"
CASES = [
    case("read", "{ thing(order_by: {id: asc}) { id p many lives spot span box } }"),
    case("types", '{ row: __type(name: "thing") { fields %s } new: __type(name: "thing_insert_input") { inputFields %s } }'
         % (SHAPE, SHAPE)),
    case("order", "{ thing(order_by: {p: asc}) { id } }"),
    case("equal", '{ thing(where: {p: {_eq: "(3,\\"a b\\")"}}) { id } }'),
    case("equal by variable", "query($v: pair_scalar) { thing(where: {p: {_eq: $v}}) { id } }", {"v": '(3,"a b")'}),
    case("greater", '{ thing(where: {p: {_gt: "(2,a)"}}) { id } }'),
    case("null", "{ thing(where: {spot: {_is_null: true}}) { id } }"),
    case("extension", '{ thing(where: {box: {_eq: "(5)"}}) { id box } }'),
    case("insert", 'mutation { insert_thing_one(object: {id: 3, p: "(9,q)", box: "(7,8)", lives: "(2,h)"}) '
         "{ p box lives } }"),
    case("domain equal", '{ thing(where: {lives: {_eq: "(2,h)"}}) { id } }'),
    case("equal one of", '{ thing(where: {p: {_in: ["(3,\\"a b\\")", "(1,z)"]}}, order_by: {id: asc}) { id } }'),
    case("equal one of by variable", "query($v: [pair_scalar!]) { thing(where: {p: {_nin: $v}}, order_by: {id: asc}) { id } }",
         {"v": ["(1,z)"]}),
    case("insert an array", 'mutation($m: [pair!]) { insert_thing_one(object: {id: 4, many: $m}) { many } }',
         {"m": ['(1,"x y")', "(2,)"]}),
    case("update", 'mutation { update_thing_by_pk(pk_columns: {id: 2}, _set: {p: "(8,w)"}) { p } }'),
    case("delete", 'mutation { delete_thing(where: {p: {_eq: "(8,w)"}}) { returning { id p } } }'),
]
# Permission filters and checks over a composite column.
CASES += [
    case("filtered", "{ thing(order_by: {id: asc}) { id } }", role="user"),
    case("checked", 'mutation { insert_thing_one(object: {id: 20, p: "(1,z)"}) { id } }', role="user"),
]

# A value that is not the type's text, which both refuse.
REFUSED = [
    case("an object", '{ thing(where: {p: {_eq: {a: 3}}}) { id } }'),
    case("a number", "{ thing(where: {p: {_eq: 5}}) { id } }"),
    case("an object by variable", "query($v: pair_scalar) { thing(where: {p: {_eq: $v}}) { id } }", {"v": {"a": 3}}),
    case("check failed", 'mutation { insert_thing_one(object: {id: 21, p: "(2,z)"}) { id } }', role="user"),
    case("malformed", 'mutation { insert_thing_one(object: {id: 9, p: "nope"}) { id } }'),
]
# v2 looks for a type of another schema on the search path alone, and fails.
OURS = [
    (case("compared outside public", "query($v: [span!]) { thing(where: {span: {_in: $v}}) { id } }", {"v": ["[1,5)", "[9,10)"]}),
     {"data": {"thing": [{"id": 1}]}}),
    (case("composite outside public", '{ thing(where: {spot: {_eq: "(1,2)"}}) { id } }'), {"data": {"thing": [{"id": 1}]}}),
    (case("written outside public", 'mutation { update_thing_by_pk(pk_columns: {id: 1}, _set: {span: "[2,3)", spot: "(6,6)"}) { span spot } }'),
     {"data": {"update_thing_by_pk": {"span": "[2,3)", "spot": {"x": 6, "y": 6}}}}),
]


def imported(admin, environment):
    admin({"type": "pg_track_table", "args": {"source": "default", "table": "thing"}})
    only = {"p": {"_eq": "(1,z)"}}
    for kind, permission in (("select", {"columns": ["id", "p"], "filter": only}), ("insert", {"columns": ["id", "p"], "check": only})):
        admin({"type": f"pg_create_{kind}_permission",
               "args": {"source": "default", "table": "thing", "role": "user", "permission": permission}})
    exported = admin({"type": "export_metadata", "args": {}})
    with tempfile.TemporaryDirectory() as directory:
        directory = Path(directory)
        source, snapshot, native = (directory / n for n in ("export.json", "catalog.json", "native.json"))
        source.write_text(json.dumps(exported.get("metadata", exported)))
        for command in ([ROOT / "zig-out/bin/pg-gql-server"], [ROOT / "zig-out/bin/pg-gql", "import", source, snapshot, native]):
            done = subprocess.run(command, capture_output=True, text=True, timeout=60,
                                  env=dict(environment, PG_GQL_EXPORT_SCHEMA_FILE=str(snapshot)))
            assert done.returncode == 0, done.stdout + done.stderr
        return json.loads(native.read_text())


def shape(body):
    return {key: sorted(json.dumps(f, sort_keys=True) for f in next(iter(found.values())))
            for key, found in body["data"].items()}


def main():
    observed = replay.run_engines(CASES + REFUSED + [spec for spec, _ in OURS], None, SEED, lambda metadata, admin: None, imported)
    failed = []
    for spec in CASES + REFUSED:
        old, new = (observed[spec["name"]][e]["body"] for e in ("hasura", "zig"))
        if spec in REFUSED:
            agreed = "errors" in old and "errors" in new
        elif spec["name"] == "types":
            agreed = shape(old) == shape(new)
        else:
            agreed = "errors" not in old and old == new
        if not agreed:
            failed.append(f"{spec['name']}\n  v2     {json.dumps(old)[:700]}\n  pg-gql {json.dumps(new)[:700]}")
    for spec, expected in OURS:
        got = observed[spec["name"]]["zig"]["body"]
        if got != expected:
            failed.append(f"{spec['name']}: {json.dumps(got)}")
    assert not failed, "\n".join(failed)
    print(f"ok: {len(CASES)} answered and {len(REFUSED)} refused as v2 does")


if __name__ == "__main__":
    main()
