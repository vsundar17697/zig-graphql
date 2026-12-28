"""Every operator v2 has for every type, wherever a filter can stand, on rows
with duplicates and nulls. The operators are read from v2's own schema, so none
is left out. Then ordering, distinct, aggregates and joins by every type, and a
session variable compared with each.

    zig build && python3 test/query/type_compare.py [--report]
"""
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from engines import Name, literal, run  # noqa: E402

# column: its type and four values it holds, then one it does not.
TYPES = {
    "i2": ("smallint", [-32768, 0, 7, 32767, 8]),
    "i4": ("int", [-2147483648, -1, 0, 2147483647, 5]),
    "i8": ("bigint", ["-9223372036854775808", 0, "9007199254740993", "9223372036854775807", "9007199254740992"]),
    "f4": ("real", [-1.5, 0, 0.25, 3.5e10, 1]),
    "f8": ("double precision", [-1.5e10, 0.1, 2, 1e-300, 0.2]),
    "n": ("numeric", ["-0.000000000000000000001", 0, "10.50", "12345678901234567890.123456789", 10.51]),
    "n2": ("numeric(12,2)", ["-10.25", 0, 10.5, "9999999999.99", 1]),
    "m": ("money", ["-$1.00", "$0.00", "$12.34", "$1,000.50", "$2.00"]),
    "tx": ("text", ["", "Ann", "ann", "a%_\\'\"\nü", "zz"]),
    "vc": ("varchar(12)", ["", "Bob", "bob", "b_b", "zz"]),
    "ch": ("char(4)", ["a", "ab", "AB", "abcd", "zz"]),
    "ci": ("citext", ["", "Cid", "CIDER", "c%d", "zz"]),
    "nm": ("name", ["a", "Ab", "ab", "a_b", "zz"]),
    "b": ("boolean", [False, True, False, True, True]),
    "d": ("date", ["0001-01-01", "2024-02-29", "2024-03-10", "9999-12-31", "2024-03-01"]),
    "ts": ("timestamp", ["1999-12-31T23:59:59.999999", "2024-02-29T00:00:00", "2024-03-10T02:30:00", "infinity", "2024-03-10T02:30:01"]),
    "tz": ("timestamptz", ["1999-12-31T23:59:59.999999+00:00", "2024-02-29T00:00:00+05:30", "2024-03-10T02:30:00-05:00",
                           "-infinity", "2024-03-10T02:30:01-05:00"]),
    "tm": ("time", ["00:00:00", "09:30:00", "09:30:00.000001", "24:00:00", "10:00:00"]),
    "tmz": ("timetz", ["00:00:00+00:00", "09:30:00+05:30", "09:30:00-08:00", "24:00:00+00:00", "10:00:00+00:00"]),
    "iv": ("interval", ["-1 days", "00:00:00", "1 mon", "1 year 2 mons 3 days 04:05:06", "30 days 00:00:01"]),
    "u": ("uuid", ["00000000-0000-0000-0000-000000000000", "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11",
                   "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a12", "ffffffff-ffff-ffff-ffff-ffffffffffff",
                   "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a13"]),
    "jb": ("jsonb", [{"a": 1, "b": [1, {"c": None}]}, {"a": "x"}, [1, "two", None], "text", {"a": 2}]),
    "by": ("bytea", ["\\x", "\\x00ff", "\\xdeadbeef", "\\xff", "\\x01"]),
    "ip": ("inet", ["10.0.0.1", "10.0.0.0/8", "192.168.0.1/24", "::1", "10.0.0.2"]),
    "net": ("cidr", ["10.0.0.0/8", "10.1.0.0/16", "192.168.0.0/24", "::/0", "10.2.0.0/16"]),
    "mac": ("macaddr", ["00:00:00:00:00:00", "08:00:2b:01:02:03", "08:00:2b:01:02:04", "ff:ff:ff:ff:ff:ff", "08:00:2b:01:02:05"]),
    "bt": ("bit(4)", ["0000", "1010", "1011", "1111", "0001"]),
    "o": ("oid", ["0", "42", "43", "4294967295", "44"]),
    "r4": ("int4range", ["empty", "[1,5)", "[1,)", "(,)", "[2,3)"]),
    "nr": ("numrange", ["empty", "[1.5,2.5]", "(1.5,2.5)", "(,)", "[1,2)"]),
    "dr": ("daterange", ["empty", "[2024-01-01,2024-02-01)", "[2024-01-01,)", "(,)", "[2024-01-02,2024-01-03)"]),
    "tv": ("tsvector", ["", "'cat'", "'cat' 'fat'", "'rat':1", "'dog'"]),
    "lt": ("ltree", ["top", "top.science", "top.science.space", "top.sport", "top.none"]),
    "hs": ("hstore", ['"a"=>"1"', '"a"=>NULL', '"a"=>"1", "b"=>"2"', "", '"c"=>"3"']),
    "mo": ("mood", ["sad", "ok", "happy", "sad", "ok"]),
    "dom": ("posint", [1, 2, 30, 2147483647, 4]),
    "ai": ("int[]", [[], [1], [1, 2], [3, 1, 2], [2, 1]]),
    "at": ("text[]", [[], ["a"], ["a", 'q"u\\o,te {}'], ["", "NULL"], ["b"]]),
    "au": ("uuid[]", [[], ["a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11"], ["00000000-0000-0000-0000-000000000000"],
                      ["a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11", "00000000-0000-0000-0000-000000000000"],
                      ["ffffffff-ffff-ffff-ffff-ffffffffffff"]]),
    "ad": ("date[]", [[], ["2024-01-01"], ["2024-01-01", "2024-02-29"], ["9999-12-31"], ["2024-01-02"]]),
}
ROWS = 12
# Operands of the operators that do not take the column's own value.
PATTERNS = {
    "like": ["%", "a%", "%n%", "_", "A__", "\\\\%", ""], "similar": ["(ann|Bob|Cid)", "%(a|b)%", ""],
    "regex": ["^a", "[[:upper:]]", "b$", "."],
}
OPERANDS = {
    "_is_null": [True, False],
    "_has_key": ["a", "two", "zz"],
    "_has_keys_any": [[], ["a", "zz"], ["two"]],
    "_has_keys_all": [[], ["a", "b"], ["two"]],
    "_contains": {"jb": [{"a": 1}, [1], {"b": [{"c": None}]}, {}, "text"]},
    "_contained_in": {"jb": [{"a": 1, "b": [1, {"c": None}], "z": 0}, [1, "two", None, 4], "text"]},
    "_cast": [{"String": {"_ilike": "%A%"}}, {"String": {"_eq": '{"a": "x"}'}}],
    "_jsonb_path_exists": ["$.a", "$.b[*].c", "$[1]"],
    "_jsonb_path_match": ["$.a == 1", "exists($.b)"],
    "_ancestor": ["top.science", "top"], "_descendant": ["top.science", "top"],
    "_ancestor_any": [["top.science", "x"], []], "_descendant_any": [["top.science", "x"], []],
    "_matches": ["top.*", "*.science.*{1}"], "_matches_any": [["x", "*.sport"], []],
    "_matches_fulltext": ["science & !space", "sport"],
}
# PostgreSQL has no text operators on `name` for v2 to ask of; and these have none to join by.
SESSION = "i2 i4 i8 tx vc ch ci b u mo".split()  # TEMPORARY: what rules take today
KEYS = [("thing", ["twin_id"], "thing", ["id"], "twin", "thing_by_twin_id")]
METADATA = {
    "version": 1, "tables": ["thing"],
    "relationships": [{"source": "thing", "name": "same_" + column, "target": "thing", "kind": "array",
                       "columns": [{"source": column, "target": column}]} for column in TYPES],
    "roles": [{"name": "by_" + column, "select": [{"collection": "thing", "columns": ["id", column],
               "predicate": {column: {"_eq": {"session": "x-hasura-value"}}}}]}
              for column in SESSION],
}


def text(value):
    """A value as PostgreSQL reads it from a string."""
    if isinstance(value, bool):
        return str(value).lower()
    if isinstance(value, list):
        return "{" + ",".join('"' + text(item).replace("\\", "\\\\").replace('"', '\\"') + '"' for item in value) + "}"
    return str(value)


def stored(column, row):
    kind, values = TYPES[column]
    which = (row * 3 + list(TYPES).index(column)) % 5
    if which == 4:
        return "NULL"
    value = json_text(values[which]) if kind == "jsonb" else text(values[which])
    return "'" + value.replace("'", "''") + "'"


def json_text(value):
    return json.dumps(value)


EXTENSIONS = ("CREATE EXTENSION citext; CREATE EXTENSION ltree; CREATE EXTENSION hstore;"
              "CREATE TYPE mood AS ENUM ('sad', 'ok', 'happy'); CREATE DOMAIN posint AS int CHECK (VALUE > 0);")
SEED = (EXTENSIONS + "CREATE TABLE thing (id int PRIMARY KEY, twin_id int REFERENCES thing, "
        + ", ".join(f"{column} {kind}" for column, (kind, _) in TYPES.items()) + ");"
        + "".join(f"INSERT INTO thing VALUES ({row}, {'NULL' if row % 4 == 1 else (row + 1) // 2}, "
                  + ", ".join(stored(column, row) for column in TYPES) + ");" for row in range(1, ROWS + 1)))
ORDERED = "order_by: {id: asc}"
# An empty session variable is refused, where v2 compares with an empty text.
STRICTER = {f"{column} session 0": {"errors": [{"message": "a session variable is not what its column holds: \"x-hasura-value\"",
                                               "extensions": {"path": "$", "code": "access-denied"}}]} for column in ("tx", "vc", "ci")}


def where(name, condition, value, kind=None, v2=None):
    """One condition in every place that takes one: `condition(operand)`. `v2`
    is one that means the same, where v2 cannot answer it."""
    def places(shown):
        return " ".join((
            f"root: thing(where: {shown}, {ORDERED}) {{ id }}",
            f"not: thing(where: {{_not: {shown}}}, {ORDERED}) {{ id }}",
            f"both: thing(where: {{_or: [{shown}, {{id: {{_eq: 1}}}}]}}, {ORDERED}) {{ id }}",
            f"object: thing(where: {{twin: {shown}}}, {ORDERED}) {{ id }}",
            f"array: thing(where: {{thing_by_twin_id: {shown}}}, {ORDERED}) {{ id }}",
            f"none: thing(where: {{_not: {{thing_by_twin_id: {shown}}}}}, {ORDERED}) {{ id }}",
            f"nested: thing({ORDERED}) {{ id thing_by_twin_id(where: {shown}, {ORDERED}) {{ id }} }}",
            "counted: thing(where: {thing_by_twin_id_aggregate: {count: {filter: %s, predicate: {_gte: 1}}}}, %s) { id }" % (shown, ORDERED),
            f"total: thing_aggregate(where: {shown}) {{ aggregate {{ count }} }}",
        ))

    instead = {"v2": "{ %s }" % places(literal(v2))} if v2 else {}
    yield {"name": name + " literal", "query": "{ %s }" % places(literal(condition(value))), **instead}
    if kind:
        yield {"name": name + " variable", "query": "query($v: %s) { %s }" % (kind, places(literal(condition(Name("$v"))))),
               "variables": {"v": value}, **instead}
    yield {"name": name + " whole", "query": "query($w: thing_bool_exp!) { %s }" % places("$w"),
           "variables": {"w": condition(value)}, **instead}


def operands(column, operator, kind):
    listed = kind.startswith("[")
    special = OPERANDS.get(operator)
    if isinstance(special, dict):
        special = special.get(column)
    if special is not None:
        return special
    for word, patterns in PATTERNS.items():
        if operator.endswith(word):
            return patterns
    values = TYPES[column][1]
    if listed and operator in ("_in", "_nin"):
        return [[], values[:1], values[1:3], values]
    return values


def shown(kind):
    if kind["kind"] == "LIST":
        return "[" + shown(kind["ofType"]) + "]"
    return shown(kind["ofType"]) + "!" if kind["kind"] == "NON_NULL" else kind["name"]


INTROSPECTION = """{
  filters: __type(name: "thing_bool_exp") { inputFields { name type { name inputFields { name type
    { kind name ofType { kind name ofType { kind name ofType { kind name ofType { kind name ofType { kind name } } } } } } } } } }
  aggregates: __type(name: "thing_aggregate_fields") { fields { name type { name fields { name } } } }
}"""


def cases(engines):
    v2, ours = (answer["data"] for answer in engines.ask(INTROSPECTION))
    for column in v2["filters"]["inputFields"]:
        if column["name"] not in TYPES:
            continue
        for operator in column["type"]["inputFields"]:
            kind = shown(operator["type"])
            for index, value in enumerate(operands(column["name"], operator["name"], kind)):
                # v2 fails on a list of arrays or of jsonb, and misses a text that
                # needs quoting in one. It is asked for each value instead.
                instead = None
                if TYPES[column["name"]][0] in ("text", "jsonb") or TYPES[column["name"]][0].endswith("[]"):
                    if operator["name"] == "_in":
                        instead = {"_or": [{column["name"]: {"_eq": item}} for item in value]}
                    elif operator["name"] == "_nin":
                        instead = {"_and": [{column["name"]: {"_neq": item}} for item in value]}
                yield from where(f"{column['name']} {operator['name']} {index}",
                                 lambda operand: {column["name"]: {operator["name"]: operand}}, value, kind, instead)
    # An operand that is null, and a variable that is null or not sent at all.
    for column, kind in (("i4", "Int"), ("tx", "String"), ("jb", "jsonb"), ("ai", "[Int!]"), ("d", "date")):
        for operator, own in (("_eq", kind), ("_neq", kind), ("_gt", kind), ("_in", f"[{kind}!]"), ("_nin", f"[{kind}!]"), ("_is_null", "Boolean")):
            yield {"name": f"{column} {operator} null", "query": "{ thing(where: {%s: {%s: null}}, %s) { id } }" % (column, operator, ORDERED)}
            for sent in ({"v": None}, {}):
                yield {"name": f"{column} {operator} variable {sent}", "variables": sent,
                       "query": "query($v: %s) { thing(where: {%s: {%s: $v}}, %s) { id } }" % (own, column, operator, ORDERED)}
        for shape in ("{%s: null}", "{%s: {}}", "{_not: {%s: {}}}", "{_or: [{%s: {}}, {}]}"):
            yield {"name": f"{column} {shape}", "query": "{ thing(where: %s, %s) { id } }" % (shape % column, ORDERED)}
    for column in TYPES:
        for direction in ("asc", "desc", "asc_nulls_first", "asc_nulls_last", "desc_nulls_first", "desc_nulls_last"):
            yield {"name": f"{column} {direction}", "query": "{ own: thing(order_by: [{%s: %s}, {id: asc}]) { id %s } "
                   "object: thing(order_by: [{twin: {%s: %s}}, {id: asc}]) { id } }" % (column, direction, column, column, direction)}
        yield {"name": f"{column} distinct", "query": "{ thing(distinct_on: %s, order_by: [{%s: asc}, {id: desc}]) { id %s } "
               "thing_aggregate { aggregate { count(columns: %s, distinct: true) } } }" % (column, column, column, column)}
        yield {"name": f"{column} join", "query": "{ thing(%s) { id same_%s(%s) { id } same_%s_aggregate { aggregate { count } } } "
               "matched: thing(where: {same_%s: {id: {_gt: 6}}}, %s) { id } }"
               % (ORDERED, column, ORDERED, column, column, ORDERED)}
        kind, values = TYPES[column]
        for index, value in enumerate(values if column in SESSION else []):
            header = json_text(value) if kind == "jsonb" else text(value)
            if "\n" not in header:
                yield {"name": f"{column} session {index}", "query": "{ thing(%s) { id %s } }" % (ORDERED, column),
                       "headers": {"x-hasura-role": "by_" + column, "x-hasura-value": header.encode().decode("latin-1")}}
    for function in v2["aggregates"]["fields"]:
        for field in function["type"].get("fields") or []:
            name, column = function["name"], field["name"]
            if column not in TYPES:
                continue
            yield {"name": f"{column} {name}", "query": "{ all: thing_aggregate { aggregate { %s { %s } } } "
                   "none: thing_aggregate(where: {id: {_lt: 0}}) { aggregate { %s { %s } } } "
                   "nested: thing(%s) { id thing_by_twin_id_aggregate { aggregate { %s { %s } } } } "
                   "ordered: thing(order_by: [{thing_by_twin_id_aggregate: {%s: {%s: desc_nulls_last}}}, {id: asc}]) { id } }"
                   % (name, column, name, column, ORDERED, name, column, name, column)}


def main():
    def observe(engines):
        differ = engines.compare(list(cases(engines)), STRICTER)
        assert not differ or "--report" in sys.argv, [case["name"] for case, _, _ in differ]

    run(METADATA, KEYS, SEED, observe)


if __name__ == "__main__":
    main()
