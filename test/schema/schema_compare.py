"""The same schema on Hasura v2 and pg-gql: views, a materialized view, a
PostgreSQL enum, an enum table, manual relationships and composite keys (G3.03).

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
CREATE VIEW adult AS SELECT id, nick FROM person;
CREATE VIEW person_count AS SELECT count(*) AS total FROM person;
CREATE MATERIALIZED VIEW person_cache AS SELECT id, mood FROM person;
"""
PAIRS = [{"source": "carrier", "target": "carrier"}, {"source": "number", "target": "number"}]
METADATA = {
    "version": 1,
    "tables": ["colour", "person", "flight", "seat", "adult", "person_count", "person_cache"],
    "enum_tables": ["colour"],
    "relationships": [
        {"source": "seat", "name": "flight", "target": "flight", "kind": "object", "columns": PAIRS},
        {"source": "flight", "name": "seats", "target": "seat", "kind": "array", "columns": PAIRS},
        {"source": "seat", "name": "sitter", "target": "adult", "kind": "object",
         "columns": [{"source": "holder", "target": "id"}]},
    ],
    "roles": [],
}


def configure(metadata, admin):
    def table(name):
        return {"schema": "public", "name": name}

    for name in metadata["tables"]:
        admin({"type": "pg_track_table", "args": {
            "source": "default", "table": table(name), "is_enum": name in metadata["enum_tables"]}})
    # pg-gql also derives a relationship from every foreign key; v2 must be told.
    admin({"type": "pg_create_object_relationship", "args": {
        "source": "default", "table": table("person"), "name": "colour_by_colour",
        "using": {"foreign_key_constraint_on": "colour"}}})
    for relationship in metadata["relationships"]:
        admin({"type": f"pg_create_{relationship['kind']}_relationship", "args": {
            "source": "default", "table": table(relationship["source"]), "name": relationship["name"],
            "using": {"manual_configuration": {
                "remote_table": table(relationship["target"]),
                "column_mapping": {pair["source"]: pair["target"] for pair in relationship["columns"]}}}}})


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
# pg-gql words refusals differently and adds what v2 lacks.
KNOWN = {"enum table string literal", "enum table unknown value"}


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
