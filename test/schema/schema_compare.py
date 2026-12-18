"""The same schema on Hasura v2 and pg-gql: views, a materialized view, a
PostgreSQL enum, an enum table, manual relationships, composite keys and renamed
columns and root fields (G3.03).

    zig build && python3 test/schema/schema_compare.py
"""
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
import replay  # noqa: E402

SEED = """
CREATE TYPE mood AS ENUM ('happy', 'sad');
CREATE TABLE colour (name text PRIMARY KEY, comment text);
INSERT INTO colour VALUES ('red', 'warm'), ('blue', NULL);
CREATE TABLE person (id serial PRIMARY KEY, mood mood NOT NULL DEFAULT 'happy', nick text,
    colour text REFERENCES colour (name));
INSERT INTO person (mood, nick, colour) VALUES ('sad', 'ann', 'red'), ('happy', 'bob', NULL);
CREATE TABLE flight (carrier text, number int, PRIMARY KEY (carrier, number));
CREATE TABLE seat (id int PRIMARY KEY, carrier text, number int, holder int,
    FOREIGN KEY (carrier, number) REFERENCES flight (carrier, number));
INSERT INTO flight VALUES ('zz', 1);
INSERT INTO seat VALUES (1, 'zz', 1, 1), (2, NULL, 1, NULL), (3, 'zz', NULL, 2);
CREATE TABLE account (acct_id int PRIMARY KEY, "Full_Name" text NOT NULL, a int, b int, owner text NOT NULL);
CREATE TABLE entry (entry_id int PRIMARY KEY, acct_ref int REFERENCES account (acct_id), amt int NOT NULL);
INSERT INTO account VALUES (1, 'Ann', 10, 1, 'u1'), (2, 'Bob', 3, 2, 'u2'), (3, 'Alf', 7, 3, 'u1');
INSERT INTO entry VALUES (1, 1, 5), (2, 1, 8), (3, 2, 2), (4, NULL, 1);
CREATE TABLE node (node_id int PRIMARY KEY, parent_ref int REFERENCES node, label text);
INSERT INTO node VALUES (1, NULL, 'root'), (2, 1, 'left'), (3, 2, 'leaf');
CREATE VIEW adult AS SELECT id, nick FROM person;
CREATE VIEW person_count AS SELECT count(*) AS total FROM person;
CREATE MATERIALIZED VIEW person_cache AS SELECT id, mood FROM person;
"""
RENAMED = {
    "account": {"acct_id": "id", "Full_Name": "fullName", "a": "b", "b": "a", "owner": "ownedBy"},
    "entry": {"entry_id": "id", "acct_ref": "accountId", "amt": "amount"},
    "node": {"node_id": "id", "parent_ref": "parentId", "label": "name"},
}
ROOTS = {"node": {
    "select": "nodes", "select_by_pk": "nodeById", "select_aggregate": "nodeStats", "insert": "addNodes",
    "insert_one": "addNode", "update": "editNodes", "update_by_pk": "editNode", "delete": "removeNodes",
    "delete_by_pk": "removeNode"}}
PAIRS = [{"source": "carrier", "target": "carrier"}, {"source": "number", "target": "number"}]
METADATA = {
    "version": 1,
    "column_names": RENAMED,
    "root_fields": ROOTS,
    "tables": ["account", "entry", "node", "colour", "person", "flight", "seat", "adult", "person_count", "person_cache"],
    "enum_tables": ["colour"],
    "relationships": [
        {"source": "seat", "name": "flight", "target": "flight", "kind": "object", "columns": PAIRS},
        {"source": "flight", "name": "seats", "target": "seat", "kind": "array", "columns": PAIRS},
        {"source": "seat", "name": "sitter", "target": "adult", "kind": "object",
         "columns": [{"source": "holder", "target": "id"}]},
        {"source": "entry", "name": "account", "target": "account", "kind": "object",
         "columns": [{"source": "accountId", "target": "id"}]},
        {"source": "account", "name": "entries", "target": "entry", "kind": "array",
         "columns": [{"source": "id", "target": "accountId"}]},
        {"source": "node", "name": "parent", "target": "node", "kind": "object",
         "columns": [{"source": "parentId", "target": "id"}]},
    ],
    "roles": [{"name": "owner", "select": [{
        "collection": "account", "columns": ["id", "fullName", "a", "ownedBy"],
        "predicate": {"ownedBy": {"_eq": {"session": "x-hasura-user"}}},
        "insert_columns": ["id", "fullName", "a"], "insert_session_presets": {"ownedBy": "x-hasura-user"},
        "update_columns": ["fullName", "a"], "allow_delete": True}]}],
}


def stored(table_name, column):
    for database, api in RENAMED.get(table_name, {}).items():
        if api == column:
            return database
    return column


def permissions(admin, table):
    """v2 states permissions in database names."""
    def names(columns):
        return [stored("account", column) for column in columns]

    grant = METADATA["roles"][0]["select"][0]
    own = {"owner": {"_eq": "X-Hasura-User"}}
    base = {"source": "default", "table": table("account"), "role": "owner"}
    for kind, permission in (
            ("select", {"columns": names(grant["columns"]), "filter": own}),
            ("insert", {"columns": names(grant["insert_columns"]), "check": {}, "set": {"owner": "x-hasura-user"}}),
            ("update", {"columns": names(grant["update_columns"]), "filter": own, "check": None}),
            ("delete", {"filter": own})):
        admin({"type": f"pg_create_{kind}_permission", "args": dict(base, permission=permission)})


def configure(metadata, admin):
    def table(name):
        return {"schema": "public", "name": name}

    for name in metadata["tables"]:
        admin({"type": "pg_track_table", "args": {
            "source": "default", "table": table(name), "is_enum": name in metadata["enum_tables"],
            "configuration": {"custom_root_fields": ROOTS.get(name, {}), "column_config": {
                database: {"custom_name": api} for database, api in RENAMED.get(name, {}).items()}}}})
    # pg-gql also derives a relationship from every foreign key; v2 must be told.
    admin({"type": "pg_create_object_relationship", "args": {
        "source": "default", "table": table("person"), "name": "colour_by_colour",
        "using": {"foreign_key_constraint_on": "colour"}}})
    for relationship in metadata["relationships"]:
        admin({"type": f"pg_create_{relationship['kind']}_relationship", "args": {
            "source": "default", "table": table(relationship["source"]), "name": relationship["name"],
            "using": {"manual_configuration": {
                "remote_table": table(relationship["target"]),
                "column_mapping": {
                    stored(relationship["source"], pair["source"]): stored(relationship["target"], pair["target"])
                    for pair in relationship["columns"]}}}}})
    permissions(admin, table)


def case(name, query, **extra):
    return dict(name=name, query=query, **extra)


def typed(type_name, members):
    named = "kind name ofType{kind name ofType{kind name ofType{kind name}}}"
    selection = {"fields": "fields{name type{%s}}" % named, "inputFields": "inputFields{name type{%s}}" % named,
                 "enumValues": "enumValues{name}"}[members]
    return case(f"{type_name} {members}", '{__type(name:"%s"){kind %s}}' % (type_name, selection), unordered=True)


CASES = [
    typed("person", "fields"),
    typed("colour_enum", "enumValues"),
    typed("colour_enum_comparison_exp", "inputFields"),
    typed("person_bool_exp", "inputFields"),
    case("query roots", "{__schema{queryType{fields{name}}}}", unordered=True),
    case("native enum", '{ person(where: {mood: {_eq: "sad"}}) { id mood } }'),
    case("native enum variable", "query($m: mood!) { person(where: {mood: {_neq: $m}}) { nick } }",
         variables={"m": "sad"}),
    case("enum table filter", "{ person(where: {colour: {_eq: red}}) { id colour } }"),
    case("enum table string literal", '{ person(where: {colour: {_eq: "red"}}) { id } }'),
    case("enum table variable", "query($c: [colour_enum!]!) { person(where: {colour: {_in: $c}}) { id } }",
         variables={"c": ["red"]}),
    case("enum table unknown value", "{ person(where: {colour: {_eq: green}}) { id } }"),
    case("enum table rows", "{ colour(order_by: {name: asc}) { name comment } }"),
    case("insert both enums", 'mutation { insert_person_one(object: {mood: "sad", nick: "c", colour: blue}) '
         "{ id mood colour } }"),
    case("composite by pk", '{ flight_by_pk(carrier: "zz", number: 1) { seats(order_by: {id: asc}) { id } } }'),
    case("nullable composite join", "{ seat(order_by: {id: asc}) { id flight { number } } }"),
    case("manual join to a view", "{ seat(order_by: {id: asc}) { id sitter { nick } } }"),
    case("view read", "{ adult(order_by: {id: asc}) { id nick } }"),
    case("materialized view read", "{ person_cache(order_by: {id: asc}) { id mood } }"),
    case("write through a view", 'mutation { insert_adult_one(object: {nick: "d"}) { nick } }'),
]
def owner(name, query):
    return case(name, query, headers={"x-hasura-role": "owner", "x-hasura-user": "u1"})


ALL = "{ account(order_by: {id: asc}) { id fullName a b ownedBy } }"
CASES += [
    typed("account_select_column", "enumValues"),
    case("set input names", '{__type(name:"account_set_input"){inputFields{name}}}', unordered=True),
    case("renamed read", ALL),
    case("renamed filter", '{ account(where: {a: {_gt: 1}, fullName: {_like: "A%"}}) { id a b } }'),
    case("renamed distinct", "{ account(distinct_on: [ownedBy], order_by: [{ownedBy: asc}, {id: desc}]) { id ownedBy } }"),
    case("renamed join", "{ account_by_pk(id: 1) { fullName entries(order_by: {amount: desc}) "
         "{ id amount account { fullName } } } }"),
    case("renamed aggregate", '{ entry_aggregate(where: {account: {fullName: {_eq: "Ann"}}}) '
         "{ aggregate { count sum { amount } max { accountId } } nodes { accountId } } }"),
    case("renamed order by related", "{ entry(order_by: [{account: {fullName: asc}}, {id: asc}]) { id } }"),
    case("renamed order by aggregate",
         "{ account(order_by: [{entries_aggregate: {sum: {amount: asc_nulls_first}}}]) { id } }"),
    owner("role read", ALL.replace(" b ", " ")),
    owner("role insert", 'mutation { insert_account_one(object: {id: 4, fullName: "Amy", a: 6}) { id a ownedBy } }'),
    owner("role update", 'mutation { update_account(where: {a: {_gt: 0}}, _set: {fullName: "mine"}) '
          "{ affected_rows returning { id fullName a } } }"),
    owner("role delete of another's row", "mutation { delete_account_by_pk(id: 2) { id } }"),
    case("insert", 'mutation { insert_account_one(object: {id: 5, fullName: "Eve", a: 1, b: 2, ownedBy: "u3"}) '
         "{ id a b fullName } }"),
    case("upsert", 'mutation { insert_account(objects: [{id: 5, fullName: "Eva", ownedBy: "u3"}], '
         "on_conflict: {constraint: account_pkey, update_columns: [fullName, ownedBy]}) "
         "{ affected_rows returning { id fullName a ownedBy } } }"),
    case("upsert with a condition", 'mutation { insert_account(objects: [{id: 5, fullName: "Eve", ownedBy: "u3"}], '
         "on_conflict: {constraint: account_pkey, update_columns: [fullName], where: {a: {_eq: 99}}}) "
         "{ affected_rows } }"),
    case("update where", "mutation { update_account(where: {a: {_eq: 1}}, _set: {b: 9}, _inc: {a: 4}) "
         "{ affected_rows returning { id a b } } }"),
    case("update by pk", "mutation { update_account_by_pk(pk_columns: {id: 5}, _inc: {b: 1}) { a b } }"),
    case("delete through a relationship", 'mutation { delete_entry(where: {account: {fullName: {_eq: "mine"}}}) '
         "{ affected_rows returning { id accountId } } }"),
    case("delete through itself", 'mutation { removeNodes(where: {parent: {parent: {name: {_eq: "root"}}}}) '
         "{ affected_rows returning { id parentId name } } }"),
    case("renamed roots read", '{ nodes(order_by: {id: asc}) { id } nodeById(id: 1) { name } '
         "nodeStats { aggregate { count } } }"),
    case("renamed root under an alias", "{ first: nodeById(id: 1) { name } second: nodeById(id: 2) { name } }"),
    case("renamed root inserts", 'mutation { addNode(object: {id: 4, name: "d"}) { id } '
         'addNodes(objects: [{id: 5, name: "e"}]) { affected_rows } }'),
    case("renamed root updates", 'mutation { editNode(pk_columns: {id: 4}, _set: {name: "D"}) { name } '
         'editNodes(where: {id: {_eq: 5}}, _set: {name: "E"}) { returning { name } } }'),
    case("renamed root delete", "mutation { removeNode(id: 4) { name } }"),
    case("generated root name is gone", "{ node { id } }"),
    case("renamed nested children", 'mutation { insert_account_one(object: {id: 7, fullName: "Gus", ownedBy: "u7", '
         "entries: {data: [{id: 10, amount: 1}, {id: 11, amount: 2}]}}) "
         "{ fullName entries(order_by: {id: asc}) { id accountId amount account { ownedBy } } } }"),
    case("renamed nested parent", 'mutation { insert_entry(objects: [{id: 12, amount: 3, account: {data: '
         '{id: 8, fullName: "Hy", ownedBy: "u8"}}}]) { affected_rows returning { id accountId account { fullName } } } }'),
    case("renamed nested self", 'mutation { addNode(object: {id: 6, name: "f", parent: {data: {id: 7, name: "g"}}}) '
         "{ id parentId parent { name } } }"),
    case("composite nested", 'mutation { insert_flight_one(object: {carrier: "yy", number: 9, '
         "seats: {data: [{id: 4, holder: 1}]}}) { seats { id carrier number flight { number } } } }"),
    case("delete by pk", "mutation { delete_account_by_pk(id: 5) { id fullName a } }"),
    case("state afterwards", ALL),
]
# pg-gql words refusals differently and adds what v2 lacks.
KNOWN = {"enum table string literal", "enum table unknown value", "generated root name is gone"}


def main():
    observed = replay.run_engines(CASES, METADATA, SEED, configure)
    failed = []
    for name, result in observed.items():
        if name in KNOWN:
            assert all(result[engine]["body"].get("errors") for engine in ("hasura", "zig")), (name, result)
        elif not result["match"]:
            failed.append(name)
            print(name, *(f"  {engine}: {json.dumps(result[engine]['body'])[:1200]}" for engine in ("hasura", "zig")), sep="\n")
    assert not failed, failed
    print(f"schema comparison passed: {len(CASES) - len(KNOWN)} agree, {len(KNOWN)} refused by both")


if __name__ == "__main__":
    main()
