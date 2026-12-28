"""Import tracked functions, computed fields and native queries from v2 and
compare the imported project with v2 (G3.07).

    zig build && python3 test/import/database_logic_e2e.py
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test/replay", "test/query"):
    sys.path.insert(0, str(ROOT / directory))
import replay  # noqa: E402
from query_compare import same  # noqa: E402

SEED = """
CREATE TABLE item (id serial PRIMARY KEY, name text NOT NULL, price int, owner text);
INSERT INTO item (name, price, owner) VALUES ('apple', 3, 'u1'), ('banana', 5, 'u2'), ('cherry', 9, 'u1');
CREATE FUNCTION search_item(q text) RETURNS SETOF item LANGUAGE sql STABLE
    AS $$ SELECT * FROM item WHERE name ILIKE '%' || q || '%' ORDER BY id $$;
CREATE FUNCTION find_item(q text) RETURNS SETOF item LANGUAGE sql STABLE
    AS $$ SELECT * FROM item WHERE name ILIKE '%' || q || '%' ORDER BY id $$;
CREATE FUNCTION my_items(hasura_session json) RETURNS SETOF item LANGUAGE sql STABLE
    AS $$ SELECT * FROM item WHERE owner = hasura_session->>'x-hasura-user' ORDER BY id $$;
CREATE FUNCTION add_item(n text) RETURNS SETOF item LANGUAGE sql VOLATILE
    AS $$ INSERT INTO item (name, owner) VALUES (n, 'u1') RETURNING * $$;
CREATE EXTENSION ltree;
CREATE FUNCTION under(path ltree) RETURNS SETOF item LANGUAGE sql STABLE
    AS $$ SELECT * FROM item WHERE name::ltree <@ path ORDER BY id $$;
CREATE SCHEMA shop;
CREATE TABLE shop.sale_aggregate (day date PRIMARY KEY, total int NOT NULL);
INSERT INTO shop.sale_aggregate VALUES ('2026-12-01', 7), ('2026-12-02', 9);
CREATE FUNCTION shop.close_day() RETURNS SETOF shop.sale_aggregate LANGUAGE sql VOLATILE
    AS $$ INSERT INTO shop.sale_aggregate VALUES ('2026-12-03', 6) RETURNING * $$;
CREATE FUNCTION item_label(i item) RETURNS text LANGUAGE sql STABLE AS $$ SELECT i.name || ':' || i.id $$;
"""
LOGGED_IN = {"x-hasura-role": "user", "x-hasura-user": "u1"}
# Roles whose rule is on the computed field, which they cannot read themselves.
LABELLED = {"x-hasura-role": "labelled"}
OWN_LABEL = {"x-hasura-role": "own_label", "x-hasura-labels": '{"apple:1","cherry:3"}'}
CASES = [dict(name=name, query=query, **({"headers": headers} if headers else {})) for name, query, headers in [
    ("function", '{ search_item(args: {q: "an"}) { id label } }', None),
    ("function as user", '{ search_item(args: {q: "a"}) { id label } }', LOGGED_IN),
    ("session", "{ my_items { id name } }", LOGGED_IN),
    ("native", '{ cheap(args: {below: 6}) { id title } }', None),
    ("native as user", '{ cheap(args: {below: 99}, order_by: {id: desc}) { id title } }', LOGGED_IN),
    ("native filtered by role", '{ cheap(args: {below: 99}, where: {title: {_neq: "cherry"}}) { id title } }', LOGGED_IN),
    ("native unfiltered role", "{ cheap(args: {below: 99}) { owner } }", {"x-hasura-role": "auditor"}),
    ("computed filter", '{ item(where: {label: {_like: "a%"}}) { id label } }', LOGGED_IN),
    ("rule on a computed field", "{ item(order_by: {id: asc}) { id name } }", LABELLED),
    ("rule on a computed field, of the session", "{ item(order_by: {id: asc}) { id name } }", OWN_LABEL),
    ("rule on a computed field, of a function's rows", '{ search_item(args: {q: "e"}) { id name } }', LABELLED),
    ("write", 'mutation { add_item(args: {n: "fig"}) { id label } }', LOGGED_IN),
    ("named root", '{ find(args: {q: "an"}) { id } find_totals(args: {q: "a"}) { aggregate { count } } }', None),
    ("extension type argument", '{ under(args: {path: "apple"}) { id name } }', None),
    ("table named _aggregate", "{ shop_sale_aggregate(order_by: {day: asc}) { day total } shop_sale_aggregate_by_pk(day: \"2026-12-02\") { total } }", None),
    ("aggregate of that table", "{ shop_sale_aggregate_aggregate { aggregate { count sum { total } } } }", None),
    ("writes unless told otherwise", "mutation { shop_close_day { day total } }", None),
    ("stored", "{ item(order_by: {id: asc}) { name label } }", None),
]]
# Both must refuse these; their wording differs.
REFUSED = [dict(name="computed field hidden", query="{ item { label } }", headers=LABELLED),
           dict(name="native hidden column", query="{ cheap(args: {below: 99}) { owner } }", headers=LOGGED_IN),
           dict(name="native unknown role", query="{ cheap(args: {below: 99}) { id } }", headers={"x-hasura-role": "nobody"})]


def configure(_, admin):
    source = {"source": "default"}

    def call(kind, **args):
        admin({"type": kind, "args": dict(source, **args)})

    call("pg_track_table", table="item")
    call("pg_track_function", function="search_item")
    call("pg_track_function", function="find_item", configuration={
        "custom_root_fields": {"function": "find", "function_aggregate": "find_totals"}})
    call("pg_track_function", function="under")
    call("pg_track_table", table={"schema": "shop", "name": "sale_aggregate"})
    call("pg_track_function", function={"schema": "shop", "name": "close_day"})
    call("pg_track_function", function="my_items", configuration={"session_argument": "hasura_session"})
    call("pg_track_function", function="add_item", configuration={"exposed_as": "mutation"})
    call("pg_add_computed_field", table="item", name="label", definition={"function": "item_label"})
    call("pg_track_logical_model", name="hit", fields=[
        {"name": "id", "type": "integer", "nullable": False}, {"name": "title", "type": "text", "nullable": True},
        {"name": "owner", "type": "text", "nullable": True}])
    call("pg_track_native_query", type="query", root_field_name="cheap", returns="hit",
         code="SELECT id, name AS title, owner FROM item WHERE price < {{below}} ORDER BY id",
         arguments={"below": {"type": "integer", "nullable": False}})
    call("pg_create_logical_model_select_permission", name="hit", role="user", permission={
        "columns": ["id", "title"],
        "filter": {"_or": [{"owner": {"_eq": "X-Hasura-User"}}, {"_not": {"id": {"_lt": 3}}}]}})
    call("pg_create_logical_model_select_permission", name="hit", role="auditor", permission={
        "columns": ["id", "title", "owner"], "filter": {}})
    call("pg_create_select_permission", table="item", role="user", permission={
        "columns": ["id", "name"], "computed_fields": ["label"], "filter": {}})
    call("pg_create_function_permission", function="add_item", role="user")
    for role, rule in ((LABELLED, {"_like": "%an%"}), (OWN_LABEL, {"_in": "X-Hasura-Labels"})):
        call("pg_create_select_permission", table="item", role=role["x-hasura-role"], permission={
            "columns": ["id", "name"], "filter": {"label": rule}})


def prepare(admin, environment):
    exported = admin({"type": "export_metadata", "version": 2, "args": {}})["metadata"]
    with tempfile.TemporaryDirectory() as directory:
        source, catalog, native = (Path(directory) / name for name in ("v2.json", "catalog.json", "native.json"))
        source.write_text(json.dumps({"version": 3, **{k: v for k, v in exported.items() if k != "version"}}))
        subprocess.run([str(ROOT / "zig-out/bin/pg-gql-server")], check=True, timeout=60, stderr=subprocess.DEVNULL,
                       env=dict(environment, PG_GQL_EXPORT_SCHEMA_FILE=str(catalog),
                                PG_GQL_EXPORT_FUNCTIONS="search_item,find_item,under,my_items,add_item,item_label,shop.close_day"))
        done = subprocess.run([str(ROOT / "zig-out/bin/pg-gql"), "import", str(source), str(catalog), str(native)],
                              capture_output=True, text=True, timeout=60)
        if done.returncode != 0:
            raise RuntimeError(f"import failed ({done.returncode}):\n{done.stdout[-3000:]}{done.stderr[-1000:]}")
        # Anonymous callers choose their own headers, so they are never given a
        # role that passes session variables to a function.
        refused = subprocess.run(
            [str(ROOT / "zig-out/bin/pg-gql-server")], capture_output=True, text=True, timeout=60,
            env=dict(environment, PG_GQL_METADATA_FILE=str(native), PG_GQL_UNAUTHORIZED_ROLE="user",
                     PG_GQL_LISTEN_HOST="127.0.0.1", PG_GQL_LISTEN_PORT=replay.free_port()))
        assert refused.returncode != 0 and "AnonymousRoleRequiresSessionClaims" in refused.stderr, refused.stderr[-600:]
        return json.loads(native.read_text())


def main():
    observed = replay.run_engines(CASES + REFUSED, None, SEED, configure, prepare)
    refused = {case["name"] for case in REFUSED}
    failed = [name for name, result in observed.items()
              if (not all(result[engine]["body"].get("errors") and not result[engine]["body"].get("data") for engine in ("hasura", "zig"))
                  if name in refused else
                  not same(result["hasura"]["body"], result["zig"]["body"]) or result["hasura"]["body"].get("errors"))]
    for name in failed:
        print(name, observed[name]["hasura"]["body"], observed[name]["zig"]["body"], sep="\n  ")
    assert not failed, failed
    print(f"database logic import passed: {len(CASES)} calls match v2, {len(REFUSED)} refused by both")


if __name__ == "__main__":
    main()
