"""Answers whose shape PostgreSQL does not write by itself, on pg-gql and v2:
keys longer than its names, more aggregates than its functions take, and rows
nested in rows with nothing to show.

    zig build && python3 test/query/shape_compare.py
"""
import sys

import engines

WIDE = 60
SEED = f"""
CREATE TABLE maker (id int PRIMARY KEY, name text NOT NULL);
CREATE TABLE item (id int PRIMARY KEY, maker_id int REFERENCES maker, {", ".join(f"c{n} int" for n in range(WIDE))});
INSERT INTO maker VALUES (1, 'Ann'), (2, 'Bo'), (3, 'None');
INSERT INTO item SELECT n, CASE WHEN n < 5 THEN 1 + n % 2 END, {", ".join(f"n * {n}" for n in range(WIDE))} FROM generate_series(1, 5) n;
"""
METADATA = {"version": 1, "tables": ["maker", "item"], "roles": []}
KEYS = [("item", ["maker_id"], "maker", ["id"], "maker", "item_by_maker_id")]
# These two are one name to PostgreSQL, which keeps 63 bytes.
LONG = "a_name_that_goes_on_for_longer_than_postgresql_would_keep_any_of_it"
A, B, EDGE = LONG + "_a", LONG + "_b", LONG[:63]
assert len(LONG) > 63
some = lambda count: " ".join(f"c{n}" for n in range(count))
aliased = lambda count: " ".join(f"a{n}: c{n % WIDE}" for n in range(count))
ORDER = "order_by: {id: asc}"
CASES = {
    "two long keys": f"{{ item({ORDER}) {{ {A}: id {B}: c2 id }} }}",
    "a key of just 63 bytes": f"{{ item({ORDER}) {{ {EDGE}: id {EDGE[:-1]}x: c2 }} }}",
    "long keys of the root": f"{{ {A}: item({ORDER}) {{ id }} {B}: maker({ORDER}) {{ id }} }}",
    "a long key of one row": f"{{ item({ORDER}) {{ id {A}: maker {{ {B}: name __typename }} }} }}",
    "a long key of rows": f"{{ maker({ORDER}) {{ __typename {A}: item_by_maker_id({ORDER}) {{ {B}: c1 {A}: c2 }} }} }}",
    "a long key beside an aggregate": f"{{ item_aggregate({ORDER}) {{ aggregate {{ {A}: count max {{ {B}: c3 }} }} nodes {{ {A}: id }} }} }}",
    "a long key of an aggregate": f"{{ maker({ORDER}) {{ {A}: item_by_maker_id_aggregate({ORDER}) {{ aggregate {{ count }} nodes {{ {B}: id }} }} }} }}",
    "a long key and many": f"{{ item({ORDER}) {{ {A}: id {some(49)} }} }}",
    "50 of one function": f"{{ item_aggregate {{ aggregate {{ sum {{ {some(50)} }} }} }} }}",
    "20 of three": f"{{ item_aggregate {{ aggregate {{ sum {{ {some(20)} }} max {{ {some(20)} }} min {{ {some(20)} }} }} }} }}",
    "50 of three, nested": f"{{ maker({ORDER}) {{ item_by_maker_id_aggregate {{ aggregate {{ count sum {{ {some(50)} }} max {{ {some(50)} }} min {{ {some(50)} }} }} }} }} }}",
    "300 columns": f"{{ item({ORDER}) {{ {aliased(300)} }} }}",
    "nothing but a type": f"{{ item({ORDER}) {{ maker {{ __typename }} }} maker({ORDER}) {{ item_by_maker_id {{ __typename }} }} }}",
    "nobody": "{ maker(where: {id: {_eq: 3}}) { name item_by_maker_id { id } } item(where: {id: {_eq: 5}}) { id maker { name } } item_by_pk(id: 9) { id maker { name } } }",
    "a type first, last and between": f"{{ item({ORDER}) {{ a: __typename id b: __typename maker {{ c: __typename name d: __typename }} e: __typename }} }}",
}
WRITES = {
    "written, long": f"mutation {{ update_item(where: {{id: {{_lte: 2}}}}, _set: {{c1: 7}}) {{ returning {{ {A}: id {B}: c1 }} }} }}",
    "written, long and nested": f"mutation {{ update_item(where: {{id: {{_lte: 2}}}}, _set: {{c1: 8}}) {{ returning {{ {A}: id {B}: maker {{ {A}: name }} }} }} }}",
    "one written, long": f"mutation {{ update_item_by_pk(pk_columns: {{id: 3}}, _set: {{c1: 9}}) {{ {A}: id {B}: c1 }} }}",
    "one written, nothing nested": "mutation { update_item_by_pk(pk_columns: {id: 5}, _set: {c1: 9}) { maker { name } } }",
}
# What v2 cannot answer, and what should be.
ALONE = {
    "60 of one function": (f"{{ item_aggregate {{ aggregate {{ sum {{ {some(60)} }} }} }} }}",
                           {"item_aggregate": {"aggregate": {"sum": {f"c{n}": 15 * n for n in range(60)}}}}),
    "120 counts": ("{ item_aggregate { aggregate { %s } } }" % " ".join(f"a{n}: count" for n in range(120)),
                   {"item_aggregate": {"aggregate": {f"a{n}": 5 for n in range(120)}}}),
    "a long key and more": (f"{{ item_by_pk(id: 1) {{ {A}: id {aliased(120)} }} }}",
                            {"item_by_pk": {A: 1, **{f"a{n}": n % WIDE for n in range(120)}}}),
}


def main():
    def observe(both):
        for name, (query, expected) in ALONE.items():
            v2, ours = both.ask(query)
            assert "errors" in v2 and ours == {"data": expected}, (name, str(v2)[:200], str(ours)[:400])
        cases = [dict(name=name, query=query) for name, query in CASES.items()]
        # The engines share the database: nothing is read while it is written.
        differ = both.compare(cases) + both.compare([dict(name=name, query=query, lane="write") for name, query in WRITES.items()])
        assert not differ, [case["name"] for case, _, _ in differ]
        refused = [case["name"] for case in cases if "errors" in both.ask(case["query"])[1]]
        assert not refused, refused

    engines.run(METADATA, KEYS, SEED, observe)


if __name__ == "__main__":
    main()
