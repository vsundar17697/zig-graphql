"""Every type written on Hasura v2 and pg-gql: inserted, set, added to, upserted,
given in PostgreSQL's own text form, filtered on by an update and a delete, and
used as a primary key. Each type has tables of its own, which are compared again
once all has been written.

    zig build && python3 test/query/write_compare.py [--report]
"""
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from engines import Name, literal, run  # noqa: E402
from type_compare import EXTENSIONS, TYPES, json_text, operands, shown, text  # noqa: E402

TABLES = [f"{table}_{column}" for column in TYPES for table in ("own", "key")]
METADATA = {"version": 1, "tables": TABLES, "relationships": [], "roles": []}


def stored(kind, value):
    return "'" + (json_text(value) if kind == "jsonb" else text(value)).replace("'", "''") + "'"


SEED = EXTENSIONS + "".join(
    f"CREATE TABLE own_{column} (id int PRIMARY KEY, note text DEFAULT 'new', v {kind});"
    f"CREATE TABLE key_{column} (k {kind} PRIMARY KEY, note text);"
    + "".join(f"INSERT INTO own_{column} (id, v) VALUES ({row}, {stored(kind, value)});" for row, value in enumerate(values[:4], 1))
    + f"INSERT INTO own_{column} (id) VALUES (5);"
    for column, (kind, values) in TYPES.items())

LONG = 12345678901234567890  # over 64 bits
# What `_inc` adds: small ones, one that leaves the type, and one that is no number.
# (A `real` that would leave its own is refused here, where v2 stores `Infinity`.)
ADDED = {"i2": [1, -1, 40000, "1"], "i4": [1, -1, 2147483647], "i8": [1, "9007199254740993", 9.5, "x"],
         "f4": [0.5, 0.30000000000000004, "0.5"], "f8": [0.1, 1e308, 0.30000000000000004, "0.5", LONG, "x", None],
         "n": ["0.000000000000000000001", 1, 0.5, LONG], "n2": [0.01, "9999999999.99"], "m": [1, 0.5], "dom": [1, -100], "tx": ["x"], "d": [1]}
DOCUMENTS = [("_append", {"z": 1}), ("_append", [9]), ("_append", "s"), ("_prepend", {"a": 0}), ("_prepend", [9]), ("_delete_key", "a"),
             ("_delete_elem", 0), ("_delete_elem", -1), ("_delete_at_path", ["b", "1", "c"]), ("_delete_at_path", [])]
INTROSPECTION = """query($name: String!) { __type(name: $name) { inputFields { name type { name inputFields { name type
  { kind name ofType { kind name ofType { kind name ofType { kind name ofType { kind name ofType { kind name } } } } } } } } } } }"""


def lane(column, types):
    """The writes of one type, in the order they run."""
    kind, values = TYPES[column]
    own, key, listed = f"own_{column}", f"key_{column}", kind.endswith("[]")
    # v2 says which operators there are, and what the column's own type is called.
    operators = [(one["name"], shown(one["type"])) for one in types[column]]
    typed = dict(operators)["_eq"]
    row = iter(range(100, 10000))

    def case(name, query, **variables):
        return {"name": f"{column} {name}", "lane": column, "query": query, "variables": variables}

    for index, value in enumerate([*values, None]):
        yield case(f"insert {index}", "mutation { insert_%s_one(object: {id: %d, v: %s}) { note v } }" % (own, next(row), literal(value)))
        yield case(f"insert variable {index}", "mutation($v: %s) { insert_%s_one(object: {id: %d, v: $v}) { v } }" % (typed, own, next(row)), v=value)
        yield case(f"insert whole {index}", "mutation($o: [%s_insert_input!]!) { insert_%s(objects: $o) { affected_rows returning { v } } }" % (own, own),
                   o=[{"id": next(row), "v": value}, {"id": next(row)}])
        yield case(f"set {index}", "mutation($v: %s, $s: %s_set_input) { a: update_%s_by_pk(pk_columns: {id: 100}, _set: {v: %s}) { v } "
                   "b: update_%s_by_pk(pk_columns: {id: 101}, _set: {v: $v}) { v } c: update_%s(where: {id: {_eq: 102}}, _set: $s) { returning { v } } }"
                   % (typed, own, own, literal(value), own, own), v=value, s={"v": value})
        yield case(f"upsert {index}", "mutation($v: %s) { insert_%s(objects: [{id: 103, v: $v}, {id: %d, v: $v}], on_conflict: {constraint: %s_pkey, "
                   "update_columns: [v], where: {v: {_neq: %s}}}) { affected_rows returning { id v } } }" % (typed, own, next(row), own, literal(values[1])), v=value)
    if listed or kind == "jsonb":
        # As text: an array in PostgreSQL's form, a document as a string in one.
        for index, value in enumerate([*map(text, values), "{", "abc", "{NULL}", ""]):
            yield case(f"text {index}", "mutation { insert_%s_one(object: {id: %d, v: %s}) { v } }" % (own, next(row), literal(value)))
            yield case(f"text whole {index}", "mutation($o: %s_insert_input!) { insert_%s_one(object: $o) { v } }" % (own, own), o={"id": next(row), "v": value})
            yield case(f"text variable {index}", "mutation($v: %s) { insert_%s_one(object: {id: %d, v: $v}) { v } }" % (typed, own, next(row)), v=value)
            yield case(f"text set {index}", "mutation { update_%s_by_pk(pk_columns: {id: 100}, _set: {v: %s}) { v } }" % (own, literal(value)))
    for index, value in enumerate(ADDED.get(column, [])):
        if not (kind == "real" and isinstance(value, str)):  # a `Float` may be text in a variable alone: `docs/importing.md`
            yield case(f"_inc {index}", "mutation { update_%s(where: {id: {_lte: 5}}, _inc: {v: %s}) { affected_rows returning { id v } } }" % (own, literal(value)))
        yield case(f"_inc variable {index}", "mutation($v: %s) { update_%s(where: {id: {_lte: 5}}, _inc: {v: $v}) { returning { id v } } }" % (typed, own), v=value)
    for index, (operator, value) in enumerate(DOCUMENTS if kind == "jsonb" else []):
        yield case(f"{operator} {index}", "mutation($v: %s_%s_input) { update_%s(where: {id: {_lte: 5}}, %s: $v) { affected_rows returning { id v } } }"
                   % (own, operator[1:], own, operator), v={"v": value})
    # What no type takes, and what each may read in its own way.
    # (A word without quotes is no string here, and is one to v2: `error_compare.py`.)
    for index, value in enumerate(["?", True, 1.5, LONG, {"a": Name("b")}, [[1]], *([] if kind in ("text", "varchar(12)") else [Name("bare")])]):
        yield case(f"odd {index}", "mutation { insert_%s_one(object: {id: %d, v: %s}) { v } }" % (own, next(row), literal(value)))
        yield case(f"odd filter {index}", "mutation { delete_%s(where: {v: {_eq: %s}}) { affected_rows } }" % (own, literal(value)))
    for operator, operand_kind in operators:
        for index, value in enumerate(operands(column, operator, operand_kind)):
            condition = {"v": {operator: value}}
            if operator in ("_in", "_nin") and (kind in ("text", "jsonb") or listed):
                continue  # v2 fails on these: see `type_compare.py`, which asks it otherwise
            yield case(f"update where {operator} {index}", "mutation($w: %s_bool_exp!) { a: update_%s(where: %s, _set: {note: \"%s %d\"}) { affected_rows returning { id } } "
                       "b: update_%s(where: $w, _set: {note: \"again\"}) { affected_rows } }" % (own, own, literal(condition), operator, index, own), w=condition)
    for index, value in enumerate(values):
        yield case(f"delete where {index}", "mutation { delete_%s(where: {v: {_eq: %s}, id: {_gt: 110}}) { affected_rows returning { id } } }" % (own, literal(value)))
    yield case("rows left", "{ %s(order_by: {id: asc}) { id note v } }" % own)

    for index, value in enumerate(values):
        written, by = literal(value), f"$k: {typed.rstrip('!')}!"
        yield case(f"key insert {index}", "mutation { insert_%s_one(object: {k: %s, note: \"%d\"}) { k note } }" % (key, written, index))
        yield case(f"key read {index}", "query(%s) { a: %s_by_pk(k: %s) { note } b: %s_by_pk(k: $k) { k } }" % (by, key, written, key), k=value)
        yield case(f"key update {index}", "mutation(%s) { a: update_%s_by_pk(pk_columns: {k: %s}, _set: {note: \"set %d\"}) { k note } "
                   "b: update_%s_by_pk(pk_columns: {k: $k}, _set: {note: \"by variable\"}) { note } }" % (by, key, written, index, key), k=value)
        yield case(f"key upsert {index}", "mutation { insert_%s(objects: [{k: %s, note: \"up\"}], on_conflict: {constraint: %s_pkey, update_columns: [note]}) "
                   "{ affected_rows returning { k note } } }" % (key, written, key))
    yield case("keys", "{ %s(order_by: {k: asc}) { k note } }" % key)
    for index, value in enumerate(values[:3]):
        yield case(f"key delete {index}", "mutation(%s) { delete_%s_by_pk(k: %s) { note } }" % (by, key, literal(value) if index else "$k"), **({} if index else {"k": value}))
    yield case("keys left", "{ %s(order_by: {k: asc}) { k note } }" % key)


def main():
    def observe(engines):
        every = []
        for column in TYPES:
            v2, _ = engines.ask(INTROSPECTION, {"name": f"own_{column}_bool_exp"})
            fields = {one["name"]: one["type"]["inputFields"] for one in v2["data"]["__type"]["inputFields"]}
            every += lane(column, {column: fields["v"]})
        differ = engines.compare(every)
        assert not differ or "--report" in sys.argv, [case["name"] for case, _, _ in differ]

    run(METADATA, [], SEED, observe)


if __name__ == "__main__":
    main()
