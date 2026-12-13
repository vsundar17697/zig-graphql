"""Round-trip every supported PostgreSQL type against v2 (G3.06).

    zig build && python3 test/scalar/scalar_compare.py [--report]

Both engines serve a database whose time zone observes daylight saving. Cases
run in order, so reads after the writes compare what was stored.
"""
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test/replay", "test/query", "test/mutation"):
    sys.path.insert(0, str(ROOT / directory))
import replay  # noqa: E402
from query_compare import same  # noqa: E402
import surface_compare  # noqa: E402

SEED = """
CREATE EXTENSION citext; CREATE EXTENSION ltree; CREATE EXTENSION hstore;
CREATE TYPE mood AS ENUM ('sad', 'ok', 'happy');
CREATE DOMAIN posint AS int CHECK (VALUE > 0);
DO $$ BEGIN EXECUTE format('ALTER DATABASE %I SET timezone = %L', current_database(), 'America/New_York'); END $$;
CREATE TABLE sample (
  id int PRIMARY KEY, i2 smallint, i4 int, i8 bigint, f4 real, f8 double precision, n numeric,
  n2 numeric(30,10), m money, tx text, vc varchar(10), ch char(4), ci citext, nm name, b boolean, d date,
  ts timestamp, tz timestamptz, tm time, tmz timetz, iv interval, u uuid, j json, jb jsonb, by bytea,
  ip inet, net cidr, mac macaddr, mac8 macaddr8, bt bit(4), vb varbit, x xml, o oid, r4 int4range,
  r8 int8range, nr numrange, dr daterange, tsr tsrange, tzr tstzrange, mr int4multirange, tv tsvector,
  tq tsquery, pt point, dom posint, lt ltree, hs hstore, mo mood, ai int[], at text[], an numeric[],
  au uuid[], ab bigint[], atz timestamptz[], aj jsonb[], am mood[], ad date[], abo boolean[]);
INSERT INTO sample VALUES (1, 32767, 2147483647, 9223372036854775807, 1.5, 0.1,
  12345678901234567890.123456789, 1.5, 12.34, 'héllo', 'vc', 'ch', 'Mixed', 'nm', true, '2024-03-10',
  '2024-03-10 02:30:00', '2024-11-03 01:30:00-04', '23:59:59.999999', '10:00:00+05:30',
  '1 year 2 mons 3 days 04:05:06', 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', '{"b":1,  "a":[2]}',
  '{"b":1,"a":[2]}', '\\x00ff', '192.168.0.1/24', '10.0.0.0/8', '08:00:2b:01:02:03',
  '08:00:2b:01:02:03:04:05', B'1010', B'1', '<a/>', 42, '[1,5)', '[1,5)', '[1.5,2.5]',
  '[2024-01-01,2024-02-01)', '[2024-01-01 00:00,2024-01-02 00:00)',
  '[2024-01-01 00:00+00,2024-01-02 00:00+00)', '{[1,3),[5,7)}', 'fat cats', 'fat & cat', '(1,2)', 5,
  'top.science.space', 'k=>v', 'ok', '{1,NULL,3}', '{a,NULL,"b c","q\\"uote","back\\\\slash",""}',
  '{1.5,NULL,12345678901234567890.5}', '{a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11}', '{9223372036854775807,NULL}',
  '{2024-03-10 02:30:00-05}', ARRAY['{"a":1}'::jsonb, NULL], '{sad,NULL}', '{2024-01-01}', '{t,f,NULL}');
INSERT INTO sample (id, f4, f8, n, ai, at) VALUES (2, 'NaN', 'Infinity', 'NaN', '{}', '{}');
"""
METADATA = {"version": 1, "tables": ["sample"]}

COLUMNS = ("id i2 i4 i8 f4 f8 n n2 m tx vc ch ci nm b d ts tz tm tmz iv u j jb by ip net mac mac8 bt vb x o "
           "r4 r8 nr dr tsr tzr mr tv tq pt dom lt hs mo ai at an au ab atz aj am ad abo").split()
ALL = " ".join(COLUMNS)

# A variable declared `[Int!]` refuses a null element; v2 lets it through.
STRICTER = {"array null variable"}
# v2 fails to build valid SQL for these; they work here.
DIFFERENT = {
    "jb in": {"sample": [{"id": 1}]},
    "array in": {"sample": [{"id": 2}]},
    "jsonb array": {"sample": [{"id": 1}]},
    "jsonb array insert": {"insert_sample_one": {"aj": [{"z": 1}, [2], "s", None]}},
}


def configure(metadata, admin):
    admin({"type": "pg_track_table", "args": {"source": "default", "table": {"schema": "public", "name": "sample"}}})


CASES = []


def case(name, query, variables=None):
    CASES.append({"name": name, "query": query, **({"variables": variables} if variables else {})})


def rows(name, where, variables=None, declarations=""):
    case(name, f"query{declarations} {{ sample(where: {where}, order_by: {{id: asc}}) {{ id }} }}", variables)


case("every column", f"{{ sample(order_by: {{id: asc}}) {{ {ALL} }} }}")
case("json paths", '{ sample(where: {id: {_eq: 1}}) { a: j(path: "a") b: jb(path: "a[0]") } }')

# A literal of each type as a filter operand.
EQUAL = {
    "i2": "32767", "i4": "2147483647", "i8": '"9223372036854775807"', "f4": "1.5", "f8": "0.1",
    "n": '"12345678901234567890.123456789"', "n2": "1.5", "m": '"$12.34"', "tx": '"héllo"', "vc": '"vc"',
    "ch": '"ch"', "ci": '"mixed"', "nm": '"nm"', "b": "true", "d": '"2024-03-10"',
    "ts": '"2024-03-10T02:30:00"', "tz": '"2024-11-03T01:30:00-04:00"', "tm": '"23:59:59.999999"',
    "tmz": '"10:00:00+05:30"', "iv": '"1 year 2 mons 3 days 04:05:06"',
    "u": '"a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11"', "jb": '{a: [2], b: 1}', "by": '"\\\\x00ff"',
    "ip": '"192.168.0.1/24"', "net": '"10.0.0.0/8"', "mac": '"08:00:2b:01:02:03"',
    "mac8": '"08:00:2b:01:02:03:04:05"', "bt": '"1010"', "vb": '"1"', "o": '"42"', "r4": '"[1,5)"',
    "r8": '"[1,5)"', "nr": '"[1.5,2.5]"', "dr": '"[2024-01-01,2024-02-01)"', "mr": '"{[1,3),[5,7)}"',
    "tv": '"fat cats"', "tq": '"fat & cat"', "dom": "5", "lt": '"top.science.space"', "hs": '"k=>v"', "mo": "ok",
}
for column, literal in EQUAL.items():
    rows(f"{column} eq", f"{{{column}: {{_eq: {literal}}}}}")
    rows(f"{column} in", f"{{{column}: {{_in: [{literal}]}}}}")
    rows(f"{column} range", f"{{{column}: {{_gte: {literal}, _lte: {literal}}}}}")

for column in ("tx", "vc", "ch", "ci"):
    rows(f"{column} like", f'{{{column}: {{_ilike: "%", _regex: "."}}}}')
rows("ci is case-blind", '{ci: {_like: "mix%"}}')

# Numbers a double cannot hold keep every digit.
rows("decimal literal", "{n: {_eq: 12345678901234567890.123456789}}")
rows("decimal literal off by one", "{n: {_eq: 12345678901234567890.123456788}}")
rows("jsonb decimal literal", "{jb: {_eq: {b: 1.00000000000000000001, a: [2]}}}")
rows("array eq", "{ai: {_eq: [1, 2]}}")
rows("array contains", "{ai: {_contains: [3, 1]}}")
rows("array contained in", "{ai: {_contained_in: [1, 3, 5]}}")
rows("array in", "{ai: {_in: [[], [1]]}}")
rows("array gt", "{ai: {_gt: [0]}}")
rows("text array quoting", '{at: {_contains: ["b c", "q\\"uote", "back\\\\slash", ""]}}')
rows("enum array", "{am: {_contains: [sad]}}")
rows("jsonb array", "{aj: {_contains: [{a: 1}]}}")
rows("array null", "{ab: {_is_null: true}}")
rows("array variable", "{au: {_eq: $v}}", {"v": ["a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11"]}, "($v: [uuid!])")

rows("array null element", "{ai: {_eq: [1, null, 3]}}")
rows("array null element contains", "{ai: {_contains: [null]}}")
rows("array null variable", "{ai: {_eq: $v}}", {"v": [1, None, 3]}, "($v: [Int!])")
rows("ltree ancestor", '{lt: {_ancestor: "top.science.space.probe"}}')
rows("ltree descendant", '{lt: {_descendant: "top.science"}}')
rows("ltree ancestor any", '{lt: {_ancestor_any: ["top.science.space.probe", "x"]}}')
rows("ltree descendant any", '{lt: {_descendant_any: ["top.science", "x"]}}')
rows("ltree matches", '{lt: {_matches: "top.*"}}')
rows("ltree matches any", '{lt: {_matches_any: ["x.*", "top.*"]}}')
rows("ltree fulltext", '{lt: {_matches_fulltext: "science & space"}}')
rows("jsonb contains", "{jb: {_contains: {a: [2]}, _has_key: \"b\"}}")

NUMBERS = "i2 i4 i8 f4 f8 n2 dom"
for function in ("sum", "avg", "stddev", "var_pop"):
    case(f"aggregate {function}", f"{{ sample_aggregate(where: {{id: {{_eq: 1}}}}) {{ aggregate {{ {function} {{ {NUMBERS} }} }} }} }}")
case("aggregate money", "{ sample_aggregate { aggregate { sum { m } } } }")
for function in ("min", "max"):
    for column in "i2 i8 n m tx ch ci d ts tz tmz u lt ai an at".split():
        case(f"aggregate {function} {column}",
             f"{{ sample_aggregate(where: {{id: {{_eq: 1}}}}) {{ aggregate {{ {function} {{ {column} }} }} }} }}")

for column in COLUMNS:
    if column not in ("j", "x", "pt"):
        case(f"order by {column}", f"{{ sample(order_by: [{{{column}: desc}}, {{id: asc}}]) {{ id }} }}")
case("by pk", "{ sample_by_pk(id: 1) { i8 n } }")

# Writes: literals, then variables, then what was stored.
INSERT = ('id: 10, i2: -32768, i4: -2147483648, i8: "-9223372036854775808", f4: 2.5, f8: -1.25, '
          'n: "99999999999999999999.000000001", n2: 2.25, m: "1.50", tx: "a\\nb", ch: "x", ci: "Ab", b: false, '
          'd: "2024-02-29", ts: "2024-03-10 02:30:00", tz: "2024-03-10 02:30:00", tm: "24:00:00", '
          'iv: "-1 day", j: {k: [1, null]}, jb: [1, "two", null], by: "\\\\xdeadbeef", ip: "::1", '
          'r4: "empty", tv: "a b", dom: 1, lt: "a", hs: "a=>1,b=>NULL", mo: happy, ai: [1, null, 3], '
          'at: ["x,y", null, "NULL", "{}"], an: ["1.10", null], au: [], ab: [1], '
          'atz: ["2024-11-03 01:30:00"], am: [ok, happy], ad: ["2024-01-02"], abo: [true]')
case("insert literals", f"mutation {{ insert_sample_one(object: {{{INSERT}}}) {{ {ALL} }} }}")
VARIABLES = {"id": 11, "i2": 7, "i8": 9007199254740993, "n": "0.000000000000000000000001", "n2": 3.5,
             "d": "2024-01-31", "tz": "2024-11-03T01:30:00-05:00", "j": {"a": 1}, "jb": {"deep": [[1]]},
             "ai": [4, 5], "at": ["v"], "mo": "sad", "am": ["sad"]}
case("insert variables",
     "mutation($o: sample_insert_input!) { insert_sample(objects: [$o]) { affected_rows returning "
     f"{{ {ALL} }} }} }}", {"o": VARIABLES})
case("a variable of its own type",
     "mutation($v: numeric, $a: [bigint!], $t: timestamptz) { insert_sample_one(object: {id: 12, n: $v, ab: $a, tz: $t}) "
     "{ n ab tz } }", {"v": 1.5, "a": ["9223372036854775807", 1], "t": "2024-03-10 02:30:00"})
case("null element variables", "mutation($o: sample_insert_input!) { insert_sample_one(object: $o) { ai at } }",
     {"o": {"id": 13, "ai": [1, None], "at": [None, "a"]}})
case("update set", 'mutation { update_sample_by_pk(pk_columns: {id: 10}, _set: {ai: [9], jb: {x: 1}, mo: sad}) '
     "{ ai jb mo } }")
case("increment", "mutation { update_sample(where: {id: {_eq: 10}}, _inc: {i2: 1, i4: 1, i8: 1, f4: 1, f8: 0.5, "
     'n: "0.000000001", n2: 1, m: "0.50", dom: 2}) { returning { i2 i4 i8 f4 f8 n n2 m dom } } }')
case("jsonb operators", "mutation { update_sample_by_pk(pk_columns: {id: 11}, _append: {jb: {more: 1}}) { jb } }")
case("jsonb array insert", 'mutation { insert_sample_one(object: {id: 20, aj: [{z: 1}, [2], "s", null]}) { aj } }')
case("stored", f"{{ sample(order_by: {{id: asc}}, where: {{id: {{_gte: 10, _lt: 20}}}}) {{ {ALL} }} }}")

# Refused by both, leaving nothing behind.
for name, values in {
    "smallint overflow": "i2: 32768", "int overflow": "i4: 2147483648",
    "bigint overflow": 'i8: "9223372036854775808"', "numeric overflow": 'n2: "100000000000000000000.1"',
    "invalid date": 'd: "2023-02-29"', "invalid enum": "mo: angry", "invalid uuid": 'u: "x"',
    "invalid json number": 'n: "one"', "domain check": "dom: 0", "varchar too long": 'vc: "12345678901"',
    "null array element": "ai: [1, null], am: [angry]", "nested array": "ai: [[1]]",
    "object for text": "tx: {a: 1}",
}.items():
    case(name, f"mutation {{ insert_sample_one(object: {{id: 99, {values}}}) {{ id }} }}")
case("increment overflow", "mutation { update_sample(where: {id: {_eq: 1}}, _inc: {i2: 1}) { affected_rows } }")
case("nothing refused was stored", "{ sample_aggregate(where: {id: {_lt: 20}}) { aggregate { count } } }")


def schema_differences(wanted):
    query = [dict(name="schema", query=surface_compare.QUERY)]
    observed = replay.run_engines(query, METADATA, SEED, configure)["schema"]
    types = {engine: {t["name"]: t for t in observed[engine]["body"]["data"]["__schema"]["types"]}
             for engine in ("hasura", "zig")}
    failed = []
    for name, v2 in types["hasura"].items():
        if name.startswith("__") or name.endswith(surface_compare.STREAMING) or v2["kind"] == "SCALAR":
            continue
        want = surface_compare.members(v2)
        got = surface_compare.members(types["zig"].get(name, {}))
        # Sums of `bigint` and statistics of `numeric` stay exact.
        if name.endswith("_fields") and name != "sample_aggregate_fields":
            function = name.removeprefix("sample_").removesuffix("_fields")
            if function == "sum":
                want["i8"] = want["i8"].replace(") bigint", ") numeric")
            elif function not in ("min", "max"):
                for key in ("n", "n2"):
                    want[key] = want[key].replace(") Float", ") numeric")
        if want != got:
            failed.append((name, {k: (want.get(k), got.get(k))
                                  for k in want.keys() | got.keys() if want.get(k) != got.get(k)}))
    for failure in failed:
        print("schema", *failure)
    return failed


def main():
    wanted = sys.argv[1:]
    observed = replay.run_engines(CASES, METADATA, SEED, configure)
    failed, refused = [], 0
    for name, result in observed.items():
        hasura, zig = result["hasura"]["body"], result["zig"]["body"]
        if name in DIFFERENT:
            assert hasura.get("errors") and zig == {"data": DIFFERENT[name]}, (name, hasura, zig)
            continue
        if name in STRICTER:
            assert zig.get("errors") and not hasura.get("errors"), (name, hasura, zig)
            refused += 1
            continue
        if same(hasura, zig):
            refused += bool(hasura.get("errors"))
            continue
        if hasura.get("errors") and zig.get("errors"):
            refused += 1
            continue
        failed.append(name)
        a, b = hasura.get("data") or {}, zig.get("data") or {}
        pairs = [(x, y) for key in a for x, y in zip(a[key] or [], b.get(key) or []) if isinstance(x, dict)] \
            if all(isinstance(v, list) for v in a.values()) else []
        detail = [(x.get("id"), k, x[k], y.get(k)) for x, y in pairs for k in x if not same(x[k], y.get(k))]
        print(name, detail or f"v2 {json.dumps(hasura)[:600]} ours {json.dumps(zig)[:600]}")
    if wanted == ["--report"]:
        for name, result in observed.items():
            if result["hasura"]["body"].get("errors"):
                print("refused:", name, result["hasura"]["body"]["errors"][0]["message"][:100])
    print(f"{len(CASES)} cases: {len(CASES) - len(failed) - refused - len(DIFFERENT)} agree, "
          f"{refused} refused by both, {len(DIFFERENT)} work only here, {len(failed)} differ")
    types = schema_differences(wanted)
    assert wanted == ["--report"] or not (failed or types), (failed, len(types))
    print("scalar comparison passed")


if __name__ == "__main__":
    main()
