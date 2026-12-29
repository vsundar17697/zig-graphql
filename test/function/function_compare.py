"""Compare tracked functions with v2 (G3.07).

    zig build && python3 test/function/function_compare.py [--report]

Cases run in order against one database per engine.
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
CREATE TABLE maker (id serial PRIMARY KEY, name text NOT NULL);
CREATE TABLE item (id serial PRIMARY KEY, maker_id int NOT NULL REFERENCES maker, name text NOT NULL,
                   price int, owner text);
CREATE TYPE size AS ENUM ('small', 'large');
CREATE TABLE note (id serial PRIMARY KEY, body text);
INSERT INTO maker (name) VALUES ('farm'), ('mill');
INSERT INTO item (maker_id, name, price, owner) VALUES
    (1, 'apple', 3, 'u1'), (1, 'banana', 5, 'u2'), (2, 'cherry', 9, 'u1'), (2, 'date', NULL, 'u1');
CREATE FUNCTION search_item(q text, floor int DEFAULT 0) RETURNS SETOF item LANGUAGE sql STABLE
    AS $$ SELECT * FROM item WHERE name ILIKE '%' || q || '%' AND coalesce(price, 0) >= floor ORDER BY id $$;
CREATE FUNCTION all_items() RETURNS SETOF item LANGUAGE sql STABLE AS $$ SELECT * FROM item ORDER BY id $$;
CREATE FUNCTION cheap_items(below int DEFAULT 6) RETURNS SETOF item LANGUAGE sql IMMUTABLE
    AS $$ SELECT * FROM item WHERE price < below ORDER BY id $$;
CREATE FUNCTION first_item() RETURNS item LANGUAGE sql STABLE AS $$ SELECT * FROM item ORDER BY id LIMIT 1 $$;
CREATE FUNCTION my_items(hasura_session json) RETURNS SETOF item LANGUAGE sql STABLE
    AS $$ SELECT * FROM item WHERE owner = hasura_session->>'x-hasura-user' ORDER BY id $$;
CREATE FUNCTION picked(ids int[], kind size DEFAULT 'small', extra jsonb DEFAULT '{}') RETURNS SETOF item
    LANGUAGE sql STABLE AS $$ SELECT * FROM item WHERE id = ANY(ids) AND (kind = 'small' OR extra ? 'all') ORDER BY id $$;
CREATE FUNCTION add_item(n text, p int) RETURNS SETOF item LANGUAGE plpgsql VOLATILE AS $$
BEGIN
    IF p < 0 THEN RAISE EXCEPTION 'negative price'; END IF;
    RETURN QUERY INSERT INTO item (maker_id, name, price, owner) VALUES (1, n, p, 'u1') RETURNING *;
END $$;
CREATE FUNCTION add_note(b text) RETURNS note LANGUAGE sql VOLATILE
    AS $$ INSERT INTO note (body) VALUES (b) RETURNING * $$;
"""
SEED += """
CREATE FUNCTION item_label(i item) RETURNS text LANGUAGE sql STABLE AS $$ SELECT i.name || ':' || coalesce(i.price, 0) $$;
CREATE FUNCTION item_double(i item) RETURNS bigint LANGUAGE sql STABLE AS $$ SELECT i.price * 2::bigint $$;
CREATE FUNCTION item_scaled(i item, factor int DEFAULT 2) RETURNS int LANGUAGE sql STABLE AS $$ SELECT i.price * factor $$;
CREATE FUNCTION item_half(i item) RETURNS numeric LANGUAGE sql STABLE AS $$ SELECT i.price / 2.0 $$;
CREATE FUNCTION maker_cheap(m maker, below int) RETURNS SETOF item LANGUAGE sql STABLE
    AS $$ SELECT * FROM item WHERE maker_id = m.id AND price < below ORDER BY id $$;
CREATE FUNCTION maker_first(m maker) RETURNS item LANGUAGE sql STABLE
    AS $$ SELECT * FROM item WHERE maker_id = m.id ORDER BY id LIMIT 1 $$;
"""
COMPUTED = [
    {"source": "item", "name": "label", "function": "item_label"},
    {"source": "item", "name": "double", "function": "item_double"},
    {"source": "item", "name": "scaled", "function": "item_scaled"},
    {"source": "item", "name": "half", "function": "item_half"},
    {"source": "maker", "name": "cheap", "function": "maker_cheap"},
    {"source": "maker", "name": "first", "function": "maker_first"},
]
LOGICAL = [{"name": "hit", "fields": [
    {"name": "id", "type": "integer", "nullable": False},
    {"name": "title", "type": "text"},
    {"name": "price", "type": "int4"}]}]
NATIVE = [
    {"name": "find_hits", "returns": "hit",
     "sql": "SELECT id, name AS title, price FROM item WHERE name ILIKE '%' || {{q}} || '%' "
            "AND coalesce(price, 0) >= coalesce({{floor}}, 0) AND {{q}} <> 'none' -- trailing comment",
     "arguments": [{"name": "q", "type": "text"}, {"name": "floor", "type": "int", "nullable": True}]},
    {"name": "all_hits", "returns": "hit", "sql": "SELECT id, name AS title, price FROM item"},
]
FUNCTIONS = [
    {"name": "search_item"}, {"name": "all_items"}, {"name": "cheap_items"}, {"name": "first_item"},
    {"name": "my_items", "session_argument": "hasura_session"}, {"name": "picked"},
    {"name": "add_item", "exposed_as": "mutation"}, {"name": "add_note", "exposed_as": "mutation"},
]
METADATA = {
    "version": 1,
    "tables": ["maker", "item", "note"],
    "functions": FUNCTIONS,
    "computed_fields": COMPUTED,
    "logical_models": LOGICAL,
    "native_queries": NATIVE,
    "roles": [
        {"name": "user", "functions": ["add_item"], "select": [
            {"collection": "item", "columns": ["id", "name", "price", "label", "scaled"], "allow_aggregates": True,
             "predicate": {"owner": {"_eq": {"session": "x-hasura-user"}}}},
            {"collection": "hit", "columns": ["id", "title"], "predicate": {"id": {"_gt": 1}}},
        ]},
        {"name": "reader", "select": [{"collection": "item", "columns": ["id", "name"],
                                       "predicate": {"id": {"_gt": 1}}, "limit": 2}]},
        {"name": "makers", "select": [{"collection": "maker", "columns": ["id", "name"], "predicate": {}}]},
    ],
    # It sees an item's price only where `user` does.
    "inherited_roles": [{"name": "composed", "roles": ["user", "reader", "makers"]}],
}
FILTERS = {"user": {"owner": {"_eq": "x-hasura-user"}}, "reader": {"id": {"_gt": 1}}, "makers": {}}


def configure(metadata, admin):
    for table in metadata["tables"]:
        admin({"type": "pg_track_table", "args": {"source": "default", "table": table}})
    # pg-gql derives this relationship from the foreign key; v2 must be told.
    admin({"type": "pg_create_object_relationship", "args": {
        "source": "default", "table": "item", "name": "maker", "using": {"foreign_key_constraint_on": "maker_id"}}})
    for field in metadata["computed_fields"]:
        admin({"type": "pg_add_computed_field", "args": {
            "source": "default", "table": field["source"], "name": field["name"],
            "definition": {"function": field["function"]}}})
    for logical in metadata["logical_models"]:
        fields = [{"nullable": True, **field} for field in logical["fields"]]
        admin({"type": "pg_track_logical_model", "args": {"source": "default", "name": logical["name"], "fields": fields}})
    for query in metadata["native_queries"]:
        admin({"type": "pg_track_native_query", "args": {
            "source": "default", "type": "query", "root_field_name": query["name"], "code": query["sql"],
            "arguments": {a["name"]: {"type": a["type"], "nullable": a.get("nullable", False)}
                          for a in query.get("arguments", [])},
            "returns": query["returns"]}})
    for function in metadata["functions"]:
        configuration = {k: v for k, v in function.items() if k != "name"}
        admin({"type": "pg_track_function", "args": {
            "source": "default", "function": function["name"], "configuration": configuration}})
    for role in metadata["roles"]:
        for grant in role["select"]:
            if grant["collection"] == "hit":
                admin({"type": "pg_create_logical_model_select_permission", "args": {
                    "source": "default", "name": "hit", "role": role["name"],
                    "permission": {"columns": grant["columns"], "filter": {"id": {"_gt": 1}}}}})
                continue
            computed = [c["name"] for c in metadata["computed_fields"] if c["source"] == grant["collection"]]
            permission = {"columns": [c for c in grant["columns"] if c not in computed],
                          "computed_fields": [c for c in grant["columns"] if c in computed], "allow_aggregations": grant.get("allow_aggregates", False),
                          "filter": FILTERS[role["name"]]}
            if "limit" in grant:
                permission["limit"] = grant["limit"]
            admin({"type": "pg_create_select_permission", "args": {
                "source": "default", "table": grant["collection"], "role": role["name"], "permission": permission}})
        for function in role.get("functions", []):
            admin({"type": "pg_create_function_permission", "args": {
                "source": "default", "function": function, "role": role["name"]}})
    for role in metadata["inherited_roles"]:
        admin({"type": "add_inherited_role", "args": {"role_name": role["name"], "role_set": role["roles"]}})


USER = {"x-hasura-role": "user", "x-hasura-user": "u1"}
READER = {"x-hasura-role": "reader"}
COMPOSED = {"x-hasura-role": "composed", "x-hasura-user": "u1"}
CASES = []


def case(name, query, headers=None, variables=None):
    CASES.append({"name": name, "query": query, **({"headers": headers} if headers else {}),
                  **({"variables": variables} if variables else {})})


for role, headers in (("admin", None), ("user", USER), ("reader", READER)):
    case(f"{role} search", '{ search_item(args: {q: "a"}) { id name } }', headers)
    case(f"{role} search floor", '{ search_item(args: {q: "a", floor: 4}) { id name } }', headers)
    case(f"{role} filtered", '{ all_items(where: {name: {_neq: "apple"}}, order_by: {name: desc}, limit: 2, offset: 1) { id name } }', headers)
    case(f"{role} single", "{ first_item { id name } }", headers)
    case(f"{role} mine", "{ my_items { id } }", headers)
    case(f"{role} defaulted", "{ cheap_items { id } }", headers)
case("related", "{ all_items { id maker { name } } }")
case("aliases", '{ a: search_item(args: {q: "an"}) { id } b: search_item(args: {q: "rr"}) { n: name } __typename }')
case("typename", "{ all_items(limit: 1) { __typename } first_item { __typename } }")
case("aggregate", '{ search_item_aggregate(args: {q: "a"}) { aggregate { count sum { price } max { name } } nodes { id } } }')
case("user aggregate", "{ all_items_aggregate { aggregate { count } nodes { name } } }", USER)
case("distinct", "{ all_items(distinct_on: [maker_id], order_by: [{maker_id: asc}, {price: desc}]) { maker_id price } }")
case("array as text", '{ picked(args: {ids: "{1,3}"}) { id } }')
case("arrays", "{ picked(args: {ids: [1, 3]}) { id } }")
case("enum and json", '{ picked(args: {ids: [2], kind: large, extra: {all: 1}}) { id } }')
case("variables", "query($q: String!, $f: Int) { search_item(args: {q: $q, floor: $f}) { id } }", variables={"q": "a", "f": 2})
case("args variable", "query($a: search_item_args!) { search_item(args: $a) { id } }", variables={"a": {"q": "ch"}})
case("null argument", '{ search_item(args: {q: "a", floor: null}) { id } }')
case("session variable is not an argument", "{ my_items(args: {hasura_session: {}}) { id } }")
case("admin mine as user", "{ my_items { id } }", {"x-hasura-user": "u1"})
case("missing required", "{ search_item(args: {floor: 1}) { id } }")
case("no args", "{ search_item { id } }")
case("unknown argument", '{ search_item(args: {q: "a", nope: 1}) { id } }')
case("wrong argument type", '{ search_item(args: {q: "a", floor: "x"}) { id } }')
case("mutation as query", '{ add_item(args: {n: "x", p: 1}) { id } }')
case("query as mutation", "mutation { all_items { id } }")
case("reader cannot write", 'mutation { add_item(args: {n: "x", p: 1}) { id } }', READER)
case("user write", 'mutation { add_item(args: {n: "kiwi", p: 2}) { id name price } }', USER)
case("user write hidden", 'mutation { add_note(b: "x") { id } }', USER)
case("write", 'mutation { add_item(args: {n: "fig", p: 7}) { id name maker { name } } }')
case("write single", 'mutation { add_note(args: {b: "hello"}) { id body } }')
case("write filtered", 'mutation { add_item(args: {n: "plum", p: 8}, where: {price: {_lt: 0}}) { id } }')
case("failed write rolls back", 'mutation { a: add_item(args: {n: "lime", p: 1}) { id } b: add_item(args: {n: "bad", p: -1}) { id } }')
for role, headers in (("admin", None), ("user", USER), ("reader", READER)):
    case(f"{role} computed", "{ item(order_by: {id: asc}) { id label } }", headers)
    case(f"{role} computed filter", '{ item(where: {label: {_like: "%a%"}}, order_by: {label: desc}) { id } }', headers)
    case(f"{role} computed args", "{ item(order_by: {id: asc}) { scaled s: scaled(args: {factor: 3}) } }", headers)
    case(f"{role} computed ungranted", "{ item(order_by: {id: asc}) { double } }", headers)
case("computed values", "{ item(order_by: {half: desc_nulls_last}) { double half } }")
case("computed aggregate", "{ item_aggregate { aggregate { count max { label double } min { label } sum { double } } nodes { label } } }")
case("computed rows", "{ maker(order_by: {id: asc}) { name cheap(args: {below: 6}) { name label } first { id scaled } } }")
case("computed rows filtered", '{ maker(order_by: {id: asc}) { cheap(args: {below: 99}, where: {label: {_neq: "apple:3"}}, order_by: {price: desc_nulls_last}, limit: 1) { name } } }')
case("computed rows without args", "{ maker { cheap { id } } }")
case("computed rows user", "{ item(order_by: {id: asc}) { label } }", USER)
case("composed rows", "{ item(order_by: {id: asc}) { id name price label } }", COMPOSED)
case("composed function", '{ search_item(args: {q: "a"}) { id name price } }', COMPOSED)
case("composed computed rows", "{ maker(order_by: {id: asc}) { name cheap(args: {below: 99}) { id name price } first { id name price } } }", COMPOSED)
case("computed through relationship", '{ item(where: {maker: {name: {_eq: "mill"}}}, order_by: {id: asc}) { label maker { first { label } } } }')
case("computed on function root", '{ all_items(where: {label: {_like: "%an%"}}) { label scaled(args: {factor: 10}) maker { cheap(args: {below: 4}) { name } } } }')
case("computed by key", "{ item_by_pk(id: 2) { label double } }")
case("computed returning", 'mutation { insert_item_one(object: {maker_id: 2, name: "kale", price: 4}) { label scaled maker { first { name } } } }')
case("computed returning rows", 'mutation { update_item(where: {label: {_eq: "kale:4"}}, _set: {price: 6}) { affected_rows returning { label double } } }')
case("computed delete", 'mutation { delete_item(where: {label: {_eq: "kale:6"}}) { affected_rows returning { id label } } }')
case("computed not writable", 'mutation { insert_item_one(object: {maker_id: 1, name: "x", label: "y"}) { id } }')
case("computed not distinct", "{ item(distinct_on: label) { id } }")
for role, headers in (("admin", None), ("user", USER), ("reader", READER)):
    case(f"{role} native", '{ find_hits(args: {q: "a"}) { id title } all_hits(order_by: {id: asc}) { title __typename } }', headers)
    case(f"{role} native filtered", '{ all_hits(where: {title: {_like: "%an%"}}, order_by: {title: desc}, limit: 1) { id title } }', headers)
    case(f"{role} native ungranted", "{ all_hits(limit: 1) { price } }", headers)
case("native args", '{ find_hits(args: {q: "a", floor: 4}) { title price } }')
case("native null argument", '{ find_hits(args: {q: "a", floor: null}) { id } }')
case("native quoting", """{ find_hits(args: {q: "' OR true --"}) { id } }""")
case("native variables", "query($a: find_hits_arguments!, $w: hit_bool_exp_bool_exp, $o: [hit_order_by!]) { find_hits(args: $a, where: $w, order_by: $o) { id } }",
     variables={"a": {"q": "a"}, "w": {"id": {"_lt": 3}}, "o": [{"id": "desc"}]})
case("native distinct", "{ all_hits(distinct_on: price, order_by: {price: asc}, offset: 1) { price } }")
case("native missing", "{ find_hits(args: {floor: 1}) { id } }")
case("native null required", "{ find_hits(args: {q: null}) { id } }")
case("native no args", "{ find_hits { id } }")
case("native unknown argument", '{ find_hits(args: {q: "a", nope: 1}) { id } }')
case("native has no aggregate", "{ all_hits_aggregate { aggregate { count } } }")
case("model is no root", "{ hit { id } }")
case("native is no mutation", "mutation { all_hits { id } }")
case("claim no filter uses", "{ my_items { id } }", dict(READER, **{"x-hasura-user": "u1"}))
case("stored", "{ item(order_by: {id: asc}) { name price } note { body } }")

# v2 takes only the text form of an array argument; a list works here too. v2
# also hands an operator's request headers to a session argument; here an
# operator's call carries the `admin` role alone.
DIFFERENT = {
    "arrays": {"picked": [{"id": 1}, {"id": 3}]},
    "enum and json": {"picked": [{"id": 2}]},
    "admin mine as user": {"my_items": []},
}

def documented(role, type_name, field):
    """Where the computed-field schema knowingly differs: one with arguments is
    not aggregated, sums and averages keep the column rules, and rows cannot be
    filtered by the rows a computed field returns."""
    # v2 lets a role filter and order by logical model columns it cannot read.
    if role == "user" and type_name.startswith("hit_"):
        return field == "price"
    if type_name.startswith("item_") and type_name.endswith("_fields"):
        return field == "scaled" or (field == "double" and type_name in ("item_sum_fields", "item_avg_fields"))
    return (type_name, field) == ("maker_bool_exp", "first")


SCHEMA = [("admin", {}), ("user", USER), ("reader", READER)]


def schema_differences():
    cases = [dict(name=role, query=surface_compare.QUERY, headers=headers) for role, headers in SCHEMA]
    observed = replay.run_engines(cases, METADATA, SEED, configure)
    failed = []
    for role, result in observed.items():
        types = {engine: {t["name"]: t for t in result[engine]["body"]["data"]["__schema"]["types"]}
                 for engine in ("hasura", "zig")}
        row_types = [t + s for t in ("item", "maker") for s in (
            "", "_bool_exp", "_order_by", "_max_fields", "_min_fields", "_sum_fields", "_avg_fields", "_select_column",
            "_insert_input", "_set_input", "_inc_input")]
        row_types += ["hit" + s for s in ("", "_bool_exp_bool_exp", "_order_by", "_enum_name")]
        row_types += [q["name"] + "_arguments" for q in NATIVE if q.get("arguments")]
        for name in ("query_root", "mutation_root", *row_types, *(n for n in types["hasura"] if n.endswith("_args"))):
            v2 = surface_compare.members(types["hasura"].get(name, {}))
            ours = surface_compare.members(types["zig"].get(name, {}))
            functions = [f["name"] for f in FUNCTIONS + NATIVE] + ["hit"]
            if name.endswith("_root"):
                wanted = functions + [f + "_aggregate" for f in functions]
                v2 = {k: v for k, v in v2.items() if k in wanted}
                ours = {k: v for k, v in ours.items() if k in wanted}
            elif name in row_types and name.startswith(("item", "maker")):
                wanted = [c["name"] for c in COMPUTED]
                v2 = {k: v for k, v in v2.items() if k in wanted}
                ours = {k: v for k, v in ours.items() if k in wanted}
            v2 = {k: v for k, v in v2.items() if not documented(role, name, k)}
            ours = {k: v for k, v in ours.items() if not documented(role, name, k)}
            if v2 != ours:
                failed.append((role, name, {k: (v2.get(k), ours.get(k))
                                            for k in v2.keys() | ours.keys() if v2.get(k) != ours.get(k)}))
    for failure in failed:
        print("schema", *failure)
    return failed


def main():
    report = sys.argv[1:] == ["--report"]
    observed = replay.run_engines(CASES, METADATA, SEED, configure)
    failed, refused = [], 0
    for name, result in observed.items():
        hasura, zig = result["hasura"]["body"], result["zig"]["body"]
        if name in DIFFERENT:
            assert zig == {"data": DIFFERENT[name]} and hasura != zig, (name, hasura, zig)
            continue
        if same(hasura, zig):
            refused += bool(hasura.get("errors"))
            continue
        if hasura.get("errors") and zig.get("errors"):
            refused += 1
            if report:
                print("refused:", name, zig["errors"][0]["message"][:70], "| v2:", hasura["errors"][0]["message"][:90])
            continue
        failed.append(name)
        print(name, f"  hasura: {json.dumps(hasura)[:500]}", f"  zig:    {json.dumps(zig)[:500]}", sep="\n")
    print(f"{len(CASES)} cases: {len(CASES) - len(failed) - refused - len(DIFFERENT)} agree, "
          f"{refused} refused by both, {len(DIFFERENT)} differ as documented, {len(failed)} differ otherwise")
    types = schema_differences()
    assert report or not (failed or types), (failed, len(types))
    print("function comparison passed")


if __name__ == "__main__":
    main()
