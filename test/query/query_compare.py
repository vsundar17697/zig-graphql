"""Query behaviour on Hasura v2 and pg-gql: nested filters, ordering, distinct,
search and aggregates (G3.04), including ties, empty sets, null ordering and a
role restricted on the target of a relationship.

    zig build && python3 test/query/query_compare.py
"""
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
import replay  # noqa: E402

SEED = """
CREATE TABLE author (id int PRIMARY KEY, name text NOT NULL, rating int, owner text NOT NULL,
    meta jsonb, born date);
CREATE TABLE book (id int PRIMARY KEY, author_id int REFERENCES author (id), title text NOT NULL,
    price numeric, pages int, public boolean NOT NULL);
INSERT INTO author VALUES
    (1, 'Ann', 5, 'u1', '{"tags": ["a", "b"], "n": 1}', '1970-01-02'),
    (2, 'bob', NULL, 'u2', '{"tags": []}', NULL),
    (3, 'Cid', 5, 'u1', NULL, '1980-05-06'),
    (4, 'Dee', 2, 'u2', '{"n": 2}', '1990-01-01');
INSERT INTO book VALUES
    (1, 1, 'Alpha', 10.50, 100, true), (2, 1, 'beta', 10.50, NULL, false),
    (3, 1, 'Gamma', NULL, 300, true), (4, 2, 'Delta', 7, 50, false),
    (5, 4, 'Epsilon', 99.99, 10, true), (6, NULL, 'Zeta', 1, 1, true);
"""
METADATA = {
    "version": 1,
    "tables": ["author", "book"],
    "relationships": [
        {"source": "author", "name": "books", "target": "book", "kind": "array",
         "columns": [{"source": "id", "target": "author_id"}]},
    ],
    "roles": [{"name": "reader", "select": [
        {"collection": "author", "columns": ["id", "name", "rating"], "allow_aggregates": True,
         "predicate": {"owner": {"_eq": {"session": "x-hasura-user"}}}, "relationships": ["books"]},
        {"collection": "book", "columns": ["id", "author_id", "title", "price"], "allow_aggregates": True,
         "predicate": {"public": {"_eq": True}}, "relationships": ["author"], "limit": 2},
    ]}],
}


def configure(metadata, admin):
    def table(name):
        return {"schema": "public", "name": name}

    for name in metadata["tables"]:
        admin({"type": "pg_track_table", "args": {"source": "default", "table": table(name)}})
    # pg-gql also derives these from the foreign key.
    admin({"type": "pg_create_object_relationship", "args": {
        "source": "default", "table": table("book"), "name": "author",
        "using": {"foreign_key_constraint_on": "author_id"}}})
    admin({"type": "pg_create_array_relationship", "args": {
        "source": "default", "table": table("author"), "name": "book_by_author_id",
        "using": {"foreign_key_constraint_on": {"table": table("book"), "column": "author_id"}}}})
    for relationship in metadata["relationships"]:
        admin({"type": f"pg_create_{relationship['kind']}_relationship", "args": {
            "source": "default", "table": table(relationship["source"]), "name": relationship["name"],
            "using": {"manual_configuration": {
                "remote_table": table(relationship["target"]),
                "column_mapping": {pair["source"]: pair["target"] for pair in relationship["columns"]}}}}})
    for grant in metadata["roles"][0]["select"]:
        predicate = json.loads(json.dumps(grant["predicate"]).replace(
            '{"session": "x-hasura-user"}', '"X-Hasura-User"'))
        permission = {"columns": grant["columns"], "filter": predicate, "allow_aggregations": True}
        if "limit" in grant:
            permission["limit"] = grant["limit"]
        admin({"type": "pg_create_select_permission", "args": {
            "source": "default", "table": table(grant["collection"]), "role": "reader", "permission": permission}})


CASES = []


def q(name, query, **extra):
    CASES.append(dict(name=name, query=query, **extra))


def reader(name, query):
    q(name, query, headers={"x-hasura-role": "reader", "x-hasura-user": "u1"})


def books(args, fields="id"):
    return "{ book(%s) { %s } }" % (args, fields)


def authors(args, fields="id"):
    return "{ author(%s) { %s } }" % (args, fields)


# Filters and boolean/null semantics.
q("empty and", authors("where: {_and: []}, order_by: {id: asc}"))
q("empty or", authors("where: {_or: []}, order_by: {id: asc}"))
q("empty not", authors("where: {_not: {}}"))
q("empty comparison", authors("where: {rating: {}}, order_by: {id: asc}"))
q("empty where", authors("where: {}, order_by: {id: asc}"))
q("in empty", authors("where: {id: {_in: []}}"))
q("nin empty", authors("where: {id: {_nin: []}}, order_by: {id: asc}"))
q("is null false", authors("where: {rating: {_is_null: false}}, order_by: {id: asc}"))
q("neq skips null", authors("where: {rating: {_neq: 5}}"))
q("not over null", authors("where: {_not: {rating: {_eq: 5}}}"))
q("two operators", books("where: {pages: {_gt: 10, _lte: 100}}, order_by: {id: asc}"))
q("like", authors('where: {name: {_like: "%n%"}}'))
q("ilike", authors('where: {name: {_ilike: "B%"}}'))
q("nilike", authors('where: {name: {_nilike: "B%"}}, order_by: {id: asc}'))
q("regex", authors('where: {name: {_regex: "^[A-C]"}}, order_by: {id: asc}'))
q("iregex", authors('where: {name: {_iregex: "^b"}}'))
q("similar", authors('where: {name: {_similar: "(Ann|Cid)"}}, order_by: {id: asc}'))
q("jsonb contains", authors('where: {meta: {_contains: {n: 1}}}'))
q("jsonb contained", authors('where: {meta: {_contained_in: {n: 2, x: 1}}}'))
q("jsonb has key", authors('where: {meta: {_has_key: "n"}}, order_by: {id: asc}'))
q("jsonb any keys", authors('where: {meta: {_has_keys_any: ["n", "zz"]}}, order_by: {id: asc}'))
q("jsonb all keys", authors('where: {meta: {_has_keys_all: ["n", "tags"]}}'))
q("jsonb path", authors("order_by: {id: asc}", 'meta(path: "tags") first: meta(path: "$.tags[0]")'))
q("jsonb cast", authors('where: {meta: {_cast: {String: {_ilike: "%TAGS%"}}}}, order_by: {id: asc}'))
q("jsonb cast two operators", authors('where: {meta: {_cast: {String: {_like: "%n%", _nlike: "%tags%"}}}}'))
q("jsonb cast in", authors('where: {meta: {_cast: {String: {_in: ["{\\"n\\": 2}"]}}}}'))
q("jsonb path exists", authors('where: {meta: {_jsonb_path_exists: "$.tags[*]"}}, order_by: {id: asc}'))
q("jsonb path match", authors('where: {meta: {_jsonb_path_match: "$.n > 1"}}'))
q("jsonb path exists variable", "query($p: String!) { author(where: {meta: {_jsonb_path_exists: $p}}) { id } }",
  variables={"p": "$.n"})
q("jsonb path bad", authors('where: {meta: {_jsonb_path_exists: "nonsense ["}}'))
q("date compare", authors('where: {born: {_gt: "1975-01-01"}}, order_by: {id: asc}', "id born"))
q("jsonb path forms", authors("order_by: {id: asc}",
  'a: meta(path: "n") b: meta(path: "$.tags[1]") c: meta(path: "$[\'tags\']") d: meta(path: "missing.x") '
  ''))
q("jsonb path on insert", 'mutation { insert_author_one(object: {id: 9, name: "Zed", owner: "u9", '
  'meta: {tags: ["q"]}}) { meta(path: "tags") } }')
# Relationship predicates.
q("through array", authors('where: {books: {title: {_eq: "beta"}}}'))
q("through object", books('where: {author: {name: {_eq: "Ann"}}}, order_by: {id: asc}'))
q("two levels", books('where: {author: {books: {pages: {_gt: 200}}}}, order_by: {id: asc}'))
q("array with and", authors('where: {books: {_and: [{public: {_eq: true}}, {price: {_gt: 50}}]}}'))
q("no related rows", authors("where: {_not: {books: {}}}"))
q("count predicate", authors("where: {books_aggregate: {count: {predicate: {_gt: 1}}}}, order_by: {id: asc}"))
q("count predicate filtered",
  authors("where: {books_aggregate: {count: {filter: {public: {_eq: true}}, predicate: {_eq: 0}}}}, order_by: {id: asc}"))
def counted(arguments, distinct, value, name=None):
    q(name or f"count of {arguments} distinct={distinct} is {value}",
      authors("where: {books_aggregate: {count: {arguments: %s, distinct: %s, predicate: {_eq: %d}}}}, order_by: {id: asc}"
              % (arguments, distinct, value)))


for arguments in ("[price]", "[pages]"):
    for value in (1, 2, 3):
        counted(arguments, "false", value)
counted("[price]", "true", 1, "distinct count")
counted("[price, pages]", "true", 3, "distinct count of two columns")
q("bool_and predicate",
  authors("where: {books_aggregate: {bool_and: {arguments: public, predicate: {_eq: true}}}}, order_by: {id: asc}"))
q("bool_or predicate", authors("where: {books_aggregate: {bool_or: {arguments: public, filter: {price: {_gt: 5}}, "
  "predicate: {_eq: false}}}}, order_by: {id: asc}"))
q("count with several operators",
  authors("where: {books_aggregate: {count: {predicate: {_gte: 1, _lt: 3, _neq: 2}}}}, order_by: {id: asc}"))
q("count predicate through object",
  books("where: {author: {books_aggregate: {count: {predicate: {_in: [3]}}}}}, order_by: {id: asc}"))
q("count predicate nested in filter", authors("where: {books_aggregate: {count: {filter: "
  "{author: {books_aggregate: {count: {predicate: {_gt: 2}}}}}, predicate: {_eq: 3}}}}"))
q("count predicate variable", "query($n: Int!) { author(where: {books_aggregate: {count: {predicate: {_gt: $n}}}}) "
  "{ id } }", variables={"n": 2})
q("count predicate without predicate", authors("where: {books_aggregate: {count: {}}}"))
reader("role bool_and", authors("where: {books_aggregate: {bool_and: {arguments: public, predicate: {_eq: true}}}}"))
reader("role count of hidden column",
       authors("where: {books_aggregate: {count: {arguments: [pages], predicate: {_gt: 0}}}}"))
reader("role aggregate filter on hidden column",
       authors("where: {books_aggregate: {count: {filter: {pages: {_gt: 0}}, predicate: {_gt: 0}}}}"))
for operator, pattern in (("_nlike", "%n%"), ("_nsimilar", "(Ann|Cid)"), ("_nregex", "^[A-C]"), ("_niregex", "^b")):
    q(operator, authors('where: {name: {%s: "%s"}}, order_by: {id: asc}' % (operator, pattern)))
q("by pk", "{ author_by_pk(id: 1) { id name } missing: author_by_pk(id: 77) { id } }")
reader("role by pk of another owner", "{ author_by_pk(id: 2) { id } own: author_by_pk(id: 1) { id } }")
reader("role order by restricted aggregate", authors("order_by: [{books_aggregate: {count: asc}}, {id: asc}]"))
reader("role order by restricted max", authors("order_by: [{books_aggregate: {max: {price: desc}}}, {id: asc}]"))
reader("role order by related", books("order_by: [{author: {name: asc_nulls_first}}, {id: asc}]"))
reader("role filter through restricted object", books('where: {author: {name: {_eq: "bob"}}}'))
reader("role filter on hidden column", books("where: {pages: {_gt: 0}}"))
reader("role order by hidden column", books("order_by: {pages: asc}"))
reader("role distinct", books("distinct_on: price, order_by: {price: asc}", "price"))
# Ordering, pagination and distinct.
q("nulls default asc", authors("order_by: [{rating: asc}, {id: asc}]", "id rating"))
q("nulls default desc", authors("order_by: [{rating: desc}, {id: asc}]", "id rating"))
q("nulls first", authors("order_by: [{rating: asc_nulls_first}, {id: asc}]"))
q("nulls last", authors("order_by: [{rating: desc_nulls_last}, {id: asc}]"))
q("ties by second key", books("order_by: [{price: asc}, {title: desc}]", "id price title"))
q("two keys in one object", books("order_by: [{public: asc, id: desc}]"))
q("order by related", books("order_by: [{author: {name: desc}}, {id: asc}]"))
q("order by related aggregate", authors("order_by: [{books_aggregate: {count: desc}}, {id: asc}]"))
q("order by related max", authors("order_by: [{books_aggregate: {max: {price: desc_nulls_last}}}, {id: asc}]"))
q("limit zero", authors("limit: 0"))
q("offset past end", authors("offset: 10"))
q("limit offset", authors("order_by: {id: asc}, limit: 2, offset: 1"))
q("distinct", authors("distinct_on: rating, order_by: [{rating: asc}, {id: asc}]", "id rating"))
q("distinct two", books("distinct_on: [author_id, price], order_by: [{author_id: asc}, {price: asc}, {id: asc}]"))
q("distinct then limit", authors("distinct_on: owner, order_by: [{owner: desc}, {id: desc}], limit: 1"))
q("distinct without order", authors("distinct_on: owner", "owner"), unordered=True)
q("distinct unmatched order", authors("distinct_on: rating, order_by: {id: asc}"))
q("negative limit", authors("limit: -1"))
q("nested arguments", authors("order_by: {id: asc}",
  "id books(where: {public: {_eq: true}}, order_by: {id: desc}, limit: 1, offset: 1) { id }"))
q("nested distinct", authors("order_by: {id: asc}",
  "books(distinct_on: price, order_by: [{price: asc}, {id: desc}]) { id price }"))
q("aliased twice", authors("where: {id: {_eq: 1}}",
  "cheap: books(where: {price: {_lt: 11}}, order_by: {id: asc}) { id } all: books(order_by: {id: asc}) { id }"))
# Aggregates.
ALL = ("aggregate { count rated: count(columns: rating) kinds: count(columns: rating, distinct: true) "
       "sum { rating } avg { rating } min { rating name } max { rating name } stddev { rating } "
       "variance { rating } var_pop { rating } }")
q("aggregates", "{ author_aggregate(order_by: {id: asc}) { %s nodes { id } } }" % ALL)
q("empty aggregates", "{ author_aggregate(where: {id: {_gt: 100}}) { %s nodes { id } } }" % ALL)
q("numeric aggregates", "{ book_aggregate { aggregate { sum { price pages } avg { price pages } "
  "max { price title } } } }")
q("aggregate with limit", "{ author_aggregate(order_by: {id: asc}, limit: 2) { aggregate { count sum { rating } } "
  "nodes { id } } }")
q("nested aggregate", authors("order_by: {id: asc}",
  "books_aggregate(where: {public: {_eq: true}}) { aggregate { count sum { price } } nodes { title } }"))
q("count of several columns", "{ book_aggregate { aggregate { count(columns: [author_id, price], distinct: true) } } }")
q("aggregate distinct_on", "{ author_aggregate(distinct_on: rating, order_by: [{rating: asc}, {id: asc}]) "
  "{ aggregate { count } nodes { id } } }")
q("relationships inside aggregate nodes", "{ author_aggregate(order_by: {id: asc}) { aggregate { count } "
  "nodes { id books(order_by: {id: asc}) { id author { name } } } } }")
q("relationship aggregate inside nodes", "{ author_aggregate(order_by: {id: asc}) "
  "{ nodes { books_aggregate { aggregate { count } } } } }")
q("relationship aggregate arguments", authors("order_by: {id: asc}",
  "big: books_aggregate(where: {pages: {_gt: 50}}) { aggregate { n: count __typename } __typename } "
  "books_aggregate(distinct_on: price, order_by: [{price: asc}, {id: asc}], limit: 2) "
  "{ aggregate { count } nodes { id } }"))
reader("role nested aggregate over limit", "{ author(order_by: {id: asc}) { books_aggregate(order_by: {id: asc}) "
       "{ aggregate { count } nodes { id } } } }")
q("by pk missing", "{ author_by_pk(id: 99) { id } }")
q("same field merged", "{ author(order_by: {id: asc}) { books { id } books { title } } }")
q("variables", "query($w: author_bool_exp!, $o: [author_order_by!], $n: Int) "
  "{ author(where: $w, order_by: $o, limit: $n) { id } }",
  variables={"w": {"rating": {"_gte": 5}}, "o": {"id": "desc"}, "n": None})
# A restricted role: rows and columns of the target stay hidden.
reader("role rows", authors("order_by: {id: asc}", "id books(order_by: {id: asc}) { id }"))
reader("role limit on target", books("order_by: {id: desc}", "id author { name }"))
reader("role filter through hidden rows", authors('where: {books: {title: {_eq: "beta"}}}'))
reader("role count predicate", authors("where: {books_aggregate: {count: {predicate: {_gt: 1}}}}, order_by: {id: asc}"))
reader("role order by aggregate", authors("order_by: [{books_aggregate: {count: desc}}, {id: desc}]"))
reader("role nested aggregate", authors("order_by: {id: asc}", "books_aggregate { aggregate { count } nodes { id } }"))
reader("role root aggregate over limit", "{ book_aggregate { aggregate { count } nodes { id } } }")
reader("role hidden column in filter", authors('where: {owner: {_eq: "u2"}}'))
reader("role hidden column in order", books("order_by: {pages: asc}"))
reader("role hidden column in aggregate", "{ book_aggregate { aggregate { sum { pages } } } }")
q("delete by a count", "mutation { delete_book(where: {author: {books_aggregate: {count: {predicate: {_gt: 2}}}}}) "
  "{ affected_rows returning { id } } }")
q("books afterwards", books("order_by: {id: asc}"))
q("role without claim", authors("order_by: {id: asc}"), headers={"x-hasura-role": "reader"})


def rows(*ids):
    return {"data": {"author": [{"id": i} for i in ids]}}


# v2 ignores `distinct` in a count filter, and fails on more than one column.
# pg-gql does what was asked.
DIFFERENT = {"distinct count": rows(1, 2, 4), "distinct count of two columns": rows(1)}


def same(v2, ours):
    """pg-gql answers numerics as strings, keeping their precision. That is the
    one difference allowed in a value."""
    if isinstance(v2, dict):
        return isinstance(ours, dict) and list(v2) == list(ours) and all(same(v2[k], ours[k]) for k in v2)
    if isinstance(v2, list):
        return isinstance(ours, list) and len(v2) == len(ours) and all(map(same, v2, ours))
    if type(v2) in (int, float) and isinstance(ours, str):
        return float(ours) == v2 or abs(float(ours) - v2) < 1e-12 * abs(v2)
    return v2 == ours


def main():
    wanted = sys.argv[1:]
    observed = replay.run_engines(CASES, METADATA, SEED, configure)
    failed, refused = [], 0
    for name, result in observed.items():
        hasura, zig = result["hasura"]["body"], result["zig"]["body"]
        if name in DIFFERENT:
            assert zig == DIFFERENT[name] and hasura != zig, (name, hasura, zig)
        if same(hasura, zig) or name in DIFFERENT:
            continue
        # Refusals are worded differently; both must refuse.
        if hasura.get("errors") and zig.get("errors"):
            refused += 1
            continue
        failed.append(name)
        print(name, f"  hasura: {json.dumps(hasura)[:600]}", f"  zig:    {json.dumps(zig)[:600]}", sep="\n")
    print(f"{len(CASES)} cases: {len(CASES) - len(failed) - refused} agree, {refused} refused by both, "
          f"{len(failed)} differ")
    assert wanted == ["--report"] or not failed, failed


if __name__ == "__main__":
    main()
