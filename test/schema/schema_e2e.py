"""Views, materialized views, enums, composite keys, joins and names across
schemas (G3.03), through a running server.

    zig build && python3 test/schema/schema_e2e.py
"""
import contextlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import uuid

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
from replay import POSTGRES, docker, free_port, http_ok, port, post, wait  # noqa: E402
sys.path.insert(0, str(ROOT / "test"))
from bind import bind  # noqa: E402

SEED = """
CREATE TYPE mood AS ENUM ('happy', 'sad');
CREATE TABLE person (id serial PRIMARY KEY, mood mood NOT NULL DEFAULT 'happy', nick text);
CREATE SCHEMA other;
CREATE TABLE other.person (id int PRIMARY KEY, note text);
CREATE TABLE flight (carrier text, number int, PRIMARY KEY (carrier, number));
CREATE TABLE seat (id int PRIMARY KEY, carrier text, number int,
    FOREIGN KEY (carrier, number) REFERENCES flight (carrier, number));
CREATE TYPE other.flight AS ENUM ('x');
CREATE TABLE tagged (id int PRIMARY KEY, tag other.flight);
CREATE TABLE colour (name text PRIMARY KEY, comment text);
INSERT INTO colour VALUES ('red', 'warm'), ('blue', NULL);
CREATE TABLE car (id int PRIMARY KEY, colour text NOT NULL REFERENCES colour (name), spare text REFERENCES colour (name));
INSERT INTO car VALUES (1, 'red', NULL), (2, 'blue', 'red');
CREATE VIEW adult AS SELECT id, nick, upper(nick) AS shout FROM person;
CREATE VIEW person_count AS SELECT count(*) AS total FROM person;
CREATE MATERIALIZED VIEW person_cache AS SELECT id, mood FROM person;
INSERT INTO person (mood, nick) VALUES ('sad', 'ann'), ('happy', 'bob');
REFRESH MATERIALIZED VIEW person_cache;
INSERT INTO other.person VALUES (1, 'elsewhere');
INSERT INTO flight VALUES ('zz', 1);
INSERT INTO seat VALUES (1, 'zz', 1), (2, NULL, 1), (3, 'zz', NULL);
"""
METADATA = {
    "version": 1,
    "enum_tables": ["colour"],
    "tables": ["colour", "car", "person", "other.person", "flight", "seat", "adult", "person_count", "person_cache"],
    "relationships": [
        {"source": "seat", "name": "flight", "target": "flight", "kind": "object",
         "columns": [{"source": "carrier", "target": "carrier"}, {"source": "number", "target": "number"}]},
        {"source": "flight", "name": "seats", "target": "seat", "kind": "array",
         "columns": [{"source": "carrier", "target": "carrier"}, {"source": "number", "target": "number"}]},
    ],
    "roles": [{"name": "sad", "select": [
        {"collection": "person", "columns": ["id", "mood", "nick"], "predicate": {"mood": {"_eq": "sad"}}}]},
        {"name": "chosen", "select": [
            {"collection": "person", "columns": ["id", "mood"],
             "predicate": {"mood": {"_in": {"session": "x-hasura-moods"}}}}]}],
}


def main():
    key = secrets.token_hex(32)
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        directory = Path(directory)
        db = docker("run", "-d", "-p", "127.0.0.1::5432", "--name", "pg-gql-schema-" + uuid.uuid4().hex,
                    "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + key, POSTGRES)
        scope.callback(docker, "rm", "-f", "-v", db)
        wait(lambda: subprocess.run(
            ["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]
        ).returncode == 0, "database startup")
        subprocess.run(["docker", "exec", "-i", db, "psql", "-q", "-v", "ON_ERROR_STOP=1", "-U", "pggql"],
                       input=SEED, text=True, check=True, stdout=subprocess.DEVNULL, timeout=60)
        bind("pggql", "127.0.0.1", port(db, 5432), "pggql", key)
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        base = dict(clean, PG_GQL_DB_PORT=port(db, 5432), PG_GQL_DB_PASSWORD=key, PG_GQL_ADMIN_SECRET=key,
                    PG_GQL_LISTEN_HOST="127.0.0.1")
        server = str(ROOT / "zig-out/bin/pg-gql-server")

        def start(metadata):
            listen = free_port()
            path = directory / f"metadata-{listen}.json"
            path.write_text(json.dumps(metadata))
            log = directory / f"server-{listen}.log"
            with log.open("w") as sink:
                process = subprocess.Popen([server], stdout=subprocess.DEVNULL, stderr=sink, env=dict(
                    base, PG_GQL_LISTEN_PORT=listen, PG_GQL_METADATA_FILE=str(path)))
            scope.callback(process.wait, timeout=10)
            scope.callback(process.terminate)
            url = f"http://127.0.0.1:{listen}"
            wait(lambda: process.poll() is not None or http_ok(url + "/readyz"), "startup")
            return (url if process.poll() is None else None), log

        url, log = start(METADATA)
        assert url, log.read_text()

        def ask(query, variables=None, role=None, **claims):
            headers = {"x-hasura-admin-secret": key, **claims}
            if role:
                headers["x-hasura-role"] = role
            body = {"query": query, **({} if variables is None else {"variables": variables})}
            return post(url + "/v1/graphql", body, headers)["body"]

        def data(query, variables=None, **kwargs):
            answer = ask(query, variables, **kwargs)
            assert not answer.get("errors"), (query, answer)
            return answer["data"]

        schema = data("{ __schema { types { name kind fields { name } inputFields { name } enumValues { name } }"
                      " mutationType { fields { name } } } }")["__schema"]
        types = {t["name"]: t for t in schema["types"]}
        # No type is empty: code generators reject one.
        for t in schema["types"]:
            members = {"OBJECT": "fields", "INPUT_OBJECT": "inputFields", "ENUM": "enumValues"}.get(t["kind"])
            assert not members or t[members], ("empty type", t["name"])
        roots = {field["name"] for field in schema["mutationType"]["fields"]}

        # Read-only relations offer no write of any kind; an updatable view
        # offers writes to the columns PostgreSQL can write through.
        for name in ("person_count", "person_cache"):
            assert not [r for r in roots if name in r], roots
        assert {"insert_adult", "update_adult", "delete_adult"} <= roots, roots
        assert [f["name"] for f in types["adult_insert_input"]["inputFields"]] == ["id", "nick"], types["adult_insert_input"]
        assert ask('mutation { insert_person_count(objects: [{total: 1}]) { affected_rows } }').get("errors")
        assert ask('mutation { delete_person_cache(where: {}) { affected_rows } }').get("errors")
        assert data("{ person_count { total } }") == {"person_count": [{"total": 2}]}
        assert data("{ person_cache(order_by: {id: asc}) { id mood } }")["person_cache"][0] == {"id": 1, "mood": "sad"}
        assert data('mutation { insert_adult_one(object: {nick: "cy"}) { nick shout } }') == {
            "insert_adult_one": {"nick": "cy", "shout": "CY"}}

        # Enums are scalars named for the type.
        assert types["mood"]["kind"] == "SCALAR" and "mood_comparison_exp" in types
        assert [r["nick"] for r in data('{ person(where: {mood: {_eq: "sad"}}) { nick } }')["person"]] == ["ann"]
        assert data("query($m: mood!) { person(where: {mood: {_neq: $m}}, order_by: {id: asc}) { nick } }",
                    {"m": "sad"})["person"][0] == {"nick": "bob"}
        refused = ask('{ person(where: {mood: {_eq: "angry"}}) { id } }')
        assert refused["errors"][0]["message"] == 'invalid input value for enum mood: "angry"', refused
        assert refused["errors"][0]["extensions"] == {"path": "$", "code": "data-exception"}, refused
        assert ask('{ person(where: {mood: {_like: "s%"}}) { id } }').get("errors")
        # Permissions compare enums too, by literal and by claim.
        assert data("{ person { nick } }", role="sad") == {"person": [{"nick": "ann"}]}
        assert len(data("{ person { id } }", role="chosen", **{"x-hasura-moods": '["happy"]'})["person"]) == 2
        assert ask("{ person { id } }", role="chosen", **{"x-hasura-moods": '["angry"]'}).get("errors")

        # An enum table's keys are the values of an enum its referrers take.
        assert types["colour_enum"]["kind"] == "ENUM"
        assert [v["name"] for v in types["colour_enum"]["enumValues"]] == ["blue", "red"]
        assert data("{ car(where: {colour: {_eq: red}}) { id colour spare } }") == {
            "car": [{"id": 1, "colour": "red", "spare": None}]}
        assert data("query($c: [colour_enum!]!) { car(where: {spare: {_in: $c}}) { id } }", {"c": ["red"]}) == {"car": [{"id": 2}]}
        assert data("{ colour(order_by: {name: asc}) { name comment } }")["colour"][0] == {"name": "blue", "comment": None}
        for wrong in ('{ car(where: {colour: {_eq: "red"}}) { id } }', "{ car(where: {colour: {_eq: green}}) { id } }",
                      "{ car(where: {colour: {_gt: red}}) { id } }"):
            assert ask(wrong).get("errors"), wrong
        assert data("mutation { insert_car_one(object: {id: 3, colour: blue}) { colour } }") == {
            "insert_car_one": {"colour": "blue"}}

        # One name in two schemas gives two collections.
        assert data("{ other_person { note } }") == {"other_person": [{"note": "elsewhere"}]}

        # Composite keys and joins; a null in either column joins nothing.
        assert data('{ flight_by_pk(carrier: "zz", number: 1) { seats(order_by: {id: asc}) { id } } }') == {
            "flight_by_pk": {"seats": [{"id": 1}]}}
        assert data("{ seat(order_by: {id: asc}) { id flight { number } } }")["seat"] == [
            {"id": 1, "flight": {"number": 1}}, {"id": 2, "flight": None}, {"id": 3, "flight": None}]

        # Refusals at startup: a write grant on a read-only relation, and two
        # names for one collection.
        writer = json.loads(json.dumps(METADATA))
        writer["roles"].append({"name": "writer", "select": [
            {"collection": "person_count", "columns": ["total"], "predicate": {}, "allow_delete": True}]})
        url, log = start(writer)
        assert url is None and "InvalidGrant" in log.read_text(), log.read_text()
        clash = dict(METADATA, collection_names={"other.person": "person"}, roles=[])
        url, log = start(clash)
        assert url is None and "DuplicateCollectionName" in log.read_text(), log.read_text()
        # An enum and a table that would take one GraphQL name.
        url, log = start(dict(METADATA, tables=METADATA["tables"] + ["tagged"]))
        assert url is None and "the schema would have two types 'flight': give a table another name in `collection_names` at $.tables" in log.read_text(), log.read_text()
        # An export reads enum rows only from the tables it is told about, and
        # the server then starts from it alone.
        for index, (extra, expected) in enumerate((({}, []), ({"PG_GQL_EXPORT_ENUM_TABLES": "colour"}, ["blue", "red"]))):
            catalog = directory / f"catalog-{index}.json"
            done = subprocess.run([server], env=dict(base, PG_GQL_EXPORT_SCHEMA_FILE=str(catalog), PG_GQL_TRACKED_TABLES="colour,car", **extra),
                                  capture_output=True, text=True, timeout=60)
            assert done.returncode == 0, done.stderr
            exported = json.loads(catalog.read_text())["rows"]["enum_values"]
            assert [row["value"] for row in exported] == expected, exported

        # Refusals: a table that is not an enum table, and one that is empty.
        url, log = start(dict(METADATA, enum_tables=["car"]))
        assert url is None and "InvalidEnumTable" in log.read_text(), log.read_text()
        subprocess.run(["docker", "exec", db, "psql", "-q", "-U", "pggql", "-c", "DELETE FROM car; DELETE FROM colour"],
                       check=True, capture_output=True, timeout=60)
        url, log = start(METADATA)
        assert url is None and "InvalidEnumTable" in log.read_text(), log.read_text()
    print("schema e2e passed")


if __name__ == "__main__":
    main()
