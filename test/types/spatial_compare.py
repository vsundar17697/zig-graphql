"""PostGIS `geometry` and `geography` (A6), compared with v2 2.50.3: read and written as
GeoJSON, and filtered with its `_st_*` operators, by a caller and by a role's rule.

    zig build && python3 test/types/spatial_compare.py
"""
import json
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
import replay  # noqa: E402

# PostGIS 3.4 on PostgreSQL 16, by digest. The image has an amd64 build only, so a Mac runs it emulated.
IMAGE = "postgis/postgis@sha256:44126d872ac91993766c341e369c539e8196614321765d36a6f1bab0419a5fa5"

SEED = r"""
CREATE EXTENSION postgis;
CREATE TABLE place (id int PRIMARY KEY, name text, pt geometry(Point, 4326), area geometry(Polygon, 4326), loc geography(Point, 4326));
INSERT INTO place VALUES
  (1, 'origin', ST_SetSRID(ST_MakePoint(0, 0), 4326), ST_GeomFromText('POLYGON((-1 -1, 1 -1, 1 1, -1 1, -1 -1))', 4326), ST_SetSRID(ST_MakePoint(0, 0), 4326)::geography),
  (2, 'east', ST_SetSRID(ST_MakePoint(5, 0), 4326), ST_GeomFromText('POLYGON((4 -1, 6 -1, 6 1, 4 1, 4 -1))', 4326), ST_SetSRID(ST_MakePoint(5, 0), 4326)::geography),
  (3, 'edge', ST_SetSRID(ST_MakePoint(1, 1), 4326), ST_GeomFromText('POLYGON((1 1, 3 1, 3 3, 1 3, 1 1))', 4326), ST_SetSRID(ST_MakePoint(1, 1), 4326)::geography),
  (4, 'nowhere', NULL, NULL, NULL);
"""


def case(name, query, variables=None, role=None, session=None):
    out = {"name": name, "query": query, "headers": {"x-hasura-role": role, **(session or {})} if role else {}}
    if variables is not None:
        out["variables"] = variables
    return out


def point(x, y):
    return {"type": "Point", "coordinates": [x, y]}


BOX = {"type": "Polygon", "coordinates": [[[-2, -2], [2, -2], [2, 2], [-2, 2], [-2, -2]]]}
LINE = {"type": "LineString", "coordinates": [[-3, 0], [3, 0]]}
SHAPE = "{ name type { kind name ofType { kind name ofType { name } } } }"


def where(column, operator, value):
    return "{ place(where: {%s: {%s: %s}}, order_by: {id: asc}) { id } }" % (column, operator, gql(value))


def gql(value):
    if isinstance(value, dict):
        return "{" + ", ".join(f"{k}: {gql(v)}" for k, v in value.items()) + "}"
    if isinstance(value, list):
        return "[" + ", ".join(gql(v) for v in value) + "]"
    return json.dumps(value)


def within(distance, x, y, **more):
    return {"distance": distance, "from": point(x, y), **more}


# A column, an operator of it, and what that takes. A rule of v2 has to say `use_spheroid`.
FILTERS = {
    "equal": ("pt", "_eq", point(5, 0)),
    "as a geography": ("pt", "_cast", {"geography": {"_st_d_within": within(100000, 0, 0, use_spheroid=True)}}),
    "as a geometry": ("loc", "_cast", {"geometry": {"_st_within": BOX}}),
    "contains": ("area", "_st_contains", point(0, 0)),
    "crosses": ("area", "_st_crosses", LINE),
    "spatially equal": ("pt", "_st_equals", point(5, 0)),
    "intersects": ("area", "_st_intersects", BOX),
    "overlaps": ("area", "_st_overlaps", BOX),
    "touches": ("area", "_st_touches", point(1, 1)),
    "within": ("pt", "_st_within", BOX),
    "within a distance": ("pt", "_st_d_within", within(4.5, 0, 0)),
    "within a 3D distance": ("pt", "_st_3d_d_within", within(1.5, 0, 0)),
    "intersects in 3D": ("pt", "_st_3d_intersects", point(1, 1)),
    "geography intersects": ("loc", "_st_intersects", point(0, 0)),
    "geography within a distance": ("loc", "_st_d_within", within(100000, 0, 0, use_spheroid=True)),
    "geography on a sphere": ("loc", "_st_d_within", within(100000, 0, 0, use_spheroid=False)),
}


def bound(operator, value, held):
    """What the operator takes, as session variables. What they hold goes into `held`."""
    def variable(name, part):
        held["X-Hasura-" + name] = json.dumps(part)
        return "X-Hasura-" + name

    if operator == "_cast":
        return {kind: {inner: bound(inner, part, held) for inner, part in asked.items()} for kind, asked in value.items()}
    if operator.endswith("d_within"):
        return {key: variable(key.replace("_", "-"), part) for key, part in value.items()}
    return variable("place", value)


# For each a role that reads the rows it finds, and one for which the session holds what it takes.
ROLES, HELD = {}, {}
for name, (column, operator, value) in FILTERS.items():
    role = name.replace(" ", "_")
    ROLES[role] = {column: {operator: value}}
    ROLES[role + "_bound"] = {column: {operator: bound(operator, value, HELD.setdefault(role + "_bound", {}))}}

CASES = [
    case("read", "{ place(order_by: {id: asc}) { id name pt area loc } }"),
    case("read by key", "{ place_by_pk(id: 2) { pt loc } }"),
    case("types", '{ g: __type(name: "geometry_comparison_exp") { inputFields %s } h: __type(name: "geography_comparison_exp") { inputFields %s } '
         'd: __type(name: "st_d_within_input") { inputFields %s } e: __type(name: "st_d_within_geography_input") { inputFields %s } '
         'i: __type(name: "place_insert_input") { inputFields %s } }' % ((SHAPE,) * 5)),
    case("null", "{ place(where: {pt: {_is_null: true}}) { id } }"),
    *(case(name, where(*asked)) for name, asked in FILTERS.items()),
    case("geography within a distance, on what is not said", where("loc", "_st_d_within", within(100000, 0, 0))),
    *(case(f"rule: {role}", "{ place(order_by: {id: asc}) { id } }", role=role, session=HELD.get(role)) for role in ROLES),
    case("by variable", "query($v: geometry) { place(where: {pt: {_st_within: $v}}, order_by: {id: asc}) { id } }", {"v": BOX}),
    case("equal by variable", "query($v: geometry) { place(where: {pt: {_eq: $v}}) { id } }", {"v": point(5, 0)}),
    case("insert", "mutation($g: geometry, $l: geography) { insert_place_one(object: {id: 10, name: \"new\", pt: $g, loc: $l, "
         "area: {type: \"Polygon\", coordinates: [[[0, 0], [1, 0], [1, 1], [0, 0]]]}}) { id pt area loc } }", {"g": point(2, 3), "l": point(2, 3)}),
    case("update", 'mutation { update_place_by_pk(pk_columns: {id: 2}, _set: {pt: {type: "Point", coordinates: [7, 7]}}) { pt } }'),
    case("delete", 'mutation { delete_place(where: {pt: {_st_within: %s}}) { returning { id pt } } }' % gql(BOX)),
    case("after", "{ place(order_by: {id: asc}) { id pt } }"),
]
CASES += [
    case("filtered", "{ place(order_by: {id: asc}) { id pt } }", role="user"),
]
# A value that is not GeoJSON.
REFUSED = [
    case("not equal", where("pt", "_neq", point(5, 0))),
    case("checked", 'mutation { insert_place_one(object: {id: 20, name: "x"}) { id } }', role="user"),
    case("a string", '{ place(where: {pt: {_eq: "POINT(1 2)"}}) { id } }'),
    case("a number", "{ place(where: {pt: {_eq: 5}}) { id } }"),
    case("not GeoJSON", '{ place(where: {pt: {_st_within: {a: 3}}}) { id } }'),
    case("distance missing", '{ place(where: {pt: {_st_d_within: {from: %s}}}) { id } }' % gql(point(0, 0))),
    case("check failed", 'mutation { insert_place_one(object: {id: 21, name: "y"}) { id } }', role="user"),
]


def imported(admin, environment):
    admin({"type": "pg_track_table", "args": {"source": "default", "table": "place"}})
    only = {"id": {"_lt": 3}}
    for kind, permission in (("select", {"columns": ["id", "name", "pt", "loc"], "filter": only}), ("insert", {"columns": ["id", "name", "pt", "loc"], "check": only})):
        admin({"type": f"pg_create_{kind}_permission",
               "args": {"source": "default", "table": "place", "role": "user", "permission": permission}})
    admin({"type": "bulk", "args": [{"type": "pg_create_select_permission", "args": {
        "source": "default", "table": "place", "role": role, "permission": {"columns": ["id"], "filter": rule}}} for role, rule in ROLES.items()]})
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
    return {key: sorted(json.dumps(f, sort_keys=True) for f in (found["inputFields"] or [])) for key, found in body["data"].items()}


# Where v2 fails and this answers, after the writes above.
OURS = [
    (case("equal one of", where("pt", "_in", [point(7, 7), point(2, 3)])), {"data": {"place": [{"id": 2}, {"id": 10}]}}),
]


def main():
    replay.POSTGRES = IMAGE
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
        if not agreed and spec["name"] == "types":
            failed.append("types " + json.dumps({k: {"only v2": sorted(set(shape(old)[k]) - set(shape(new)[k])), "only pg-gql": sorted(set(shape(new)[k]) - set(shape(old)[k]))}
                                                  for k in shape(old)}, indent=1))
        elif not agreed:
            failed.append(f"{spec['name']}\n  v2     {json.dumps(old)[:900]}\n  pg-gql {json.dumps(new)[:900]}")
    for spec, expected in OURS:
        got = observed[spec["name"]]["zig"]["body"]
        if got != expected:
            failed.append(f"{spec['name']}: {json.dumps(got)}")
    assert not failed, "\n".join(failed)
    print(f"ok: {len(CASES)} answered and {len(REFUSED)} refused as v2 does")


if __name__ == "__main__":
    main()
