"""Names that PostgreSQL allows and GraphQL does not (decision 0056): such a table or
column spoils nothing for the others. What asks for one is refused, with the key that
names it, and the log says what else is left out.

    zig build && python3 test/schema/names_e2e.py
"""
import contextlib
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
from replay import POSTGRES, bind, docker, free_port, http_ok, port, post, wait  # noqa: E402

SEED = """
CREATE TABLE plain (id int PRIMARY KEY, name text, "odd col" int, "1st" int, "__v" int, "naïve" int);
CREATE TABLE "order-line" (id int PRIMARY KEY, plain_id int REFERENCES plain, amount int);
CREATE TABLE "__EFMigrationsHistory" (id int PRIMARY KEY);
CREATE TABLE account ("account-id" int PRIMARY KEY, name text);
CREATE TABLE card (id int PRIMARY KEY, account int REFERENCES account, holder int);
CREATE SCHEMA "old shop";
CREATE TABLE "old shop".item (id int PRIMARY KEY);
CREATE FUNCTION "odd-find"() RETURNS SETOF plain LANGUAGE sql STABLE AS 'SELECT * FROM plain';
INSERT INTO plain VALUES (1, 'one', 2, 3, 4, 5);
INSERT INTO "order-line" VALUES (7, 1, 70);
INSERT INTO account VALUES (1, 'ann'), (2, 'bob');
INSERT INTO card VALUES (10, 1, 1), (20, 2, 1);
INSERT INTO "old shop".item VALUES (5);
"""
WHOLE = """{ __schema { types { name fields { name args { name } } inputFields { name } enumValues { name } } } }"""
NAME = re.compile(r"(?!__)[_A-Za-z][_0-9A-Za-z]*$")


def role(*grants):
    return [{"name": "user", "select": list(grants)}]


REFUSED = [
    ({"tables": ["order-line"]}, "'order-line' is no GraphQL name: give the table one in `collection_names` at $.tables[0]"),
    ({"tables": ["plain", "__EFMigrationsHistory"]}, "'__EFMigrationsHistory' is no GraphQL name: give the table one in `collection_names` at $.tables[1]"),
    ({"tables": ["old shop.item"]}, "'old shop_item' is no GraphQL name: give the table one in `collection_names` at $.tables[0]"),
    ({"tables": ["plain"], "functions": [{"name": "odd-find"}]}, "'odd-find': its name is no GraphQL name, so it cannot be a field: rename it in the database at $.functions[0]"),
    ({"tables": ["plain"], "roles": role({"collection": "plain", "columns": ["id", "odd col"]})},
     "'odd col' is no GraphQL name: give the column one in `column_names` at $.roles.user.plain.columns.odd col"),
    ({"tables": ["plain"], "roles": role({"collection": "plain", "columns": ["id"], "predicate": {}, "insert_columns": ["id", "__v"]})},
     "'__v' is no GraphQL name: give the column one in `column_names` at $.roles.user.plain.insert_columns"),
    ({"tables": ["plain"], "roles": role({"collection": "plain", "columns": ["id"], "predicate": {}, "update_columns": ["1st"]})},
     "'1st' is no GraphQL name: give the column one in `column_names` at $.roles.user.plain.update_columns"),
    ({"tables": ["account", "card"], "column_names": {"card": {"account": "account-id"}}}, "'account-id' is no GraphQL name at $.column_names.card.account"),
]
NAMED = {
    "tables": ["plain", "order-line", "account", "card", "old shop.item"],
    "collection_names": {"order-line": "order_line", "old shop.item": "old_item"},
    "column_names": {"plain": {"odd col": "odd", "1st": "first"}},
    # A rule and a relationship go by a column that is not published.
    "relationships": [{"source": "card", "name": "owner", "target": "account", "kind": "object", "columns": [{"source": "holder", "target": "account-id"}]}],
    "roles": role({"collection": "account", "columns": ["name"], "predicate": {"account-id": {"_eq": {"session": "x-hasura-user-id"}}}},
                  {"collection": "card", "columns": ["id"], "relationships": ["owner"], "predicate": {}},
                  {"collection": "plain", "columns": ["id", "odd", "first"], "predicate": {"__v": {"_eq": 4}}}),
}


def main():
    password, admin = secrets.token_hex(24), secrets.token_hex(32)
    with contextlib.ExitStack() as scope:
        directory = scope.enter_context(tempfile.TemporaryDirectory())
        database = docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + password, POSTGRES)
        scope.callback(docker, "rm", "-f", "-v", database)
        wait(lambda: subprocess.run(["docker", "exec", database, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0, "PostgreSQL")
        subprocess.run(["docker", "exec", "-i", database, "psql", "-q", "-v", "ON_ERROR_STOP=1", "-U", "pggql"], input=SEED, text=True, check=True)
        bind("pggql", "127.0.0.1", port(database, 5432), "pggql", password)
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}

        def start(number, metadata):
            """A server, its address and what it logs."""
            listen, log = free_port(), Path(directory) / f"{number}.txt"
            env = dict(clean, PG_GQL_DB_PORT=port(database, 5432), PG_GQL_DB_PASSWORD=password, PG_GQL_ADMIN_SECRET=admin, PG_GQL_LISTEN_HOST="127.0.0.1", PG_GQL_LISTEN_PORT=listen)
            if metadata:
                path = Path(directory) / f"{number}.json"
                path.write_text(json.dumps({"version": 1, **metadata}))
                env["PG_GQL_METADATA_FILE"] = str(path)
            with log.open("w") as out:
                server = subprocess.Popen([str(ROOT / "zig-out/bin/pg-gql-server")], stdout=out, stderr=out, env=env)
            scope.callback(server.wait, timeout=10)
            scope.callback(server.terminate)
            return server, f"http://127.0.0.1:{listen}", log

        def ask(url, query, **headers):
            body = post(url + "/v1/graphql", {"query": query}, {"x-hasura-admin-secret": admin, **{k.replace("_", "-"): v for k, v in headers.items()}})["body"]
            assert "errors" not in body, str(body)[:500]
            return body["data"]

        def sound(url):
            """Every name of the schema is one that GraphQL has; the names of its types."""
            types = [one for one in ask(url, WHOLE)["__schema"]["types"] if not one["name"].startswith("__")]
            names = [one["name"] for one in types]
            for one in types:
                for field in one["fields"] or []:
                    names += [field["name"], *(argument["name"] for argument in field["args"])]
                names += [other["name"] for other in (one["inputFields"] or []) + (one["enumValues"] or [])]
            assert not [name for name in names if not NAME.match(name)], [name for name in names if not NAME.match(name)]
            return {one["name"]: [field["name"] for field in one["fields"] or []] for one in types}

        # Without metadata: what has a name is served, and the log has the rest.
        server, url, log = start("found", None)
        wait(lambda: server.poll() is not None or http_ok(url + "/readyz"), "server")
        types = sound(url)
        assert types["plain"] == ["id", "name"] and types["account"] == ["name", "card_by_account", "card_by_account_aggregate"], types
        assert "plain_by_pk" in types["query_root"] and "account_by_pk" not in types["query_root"], types["query_root"]
        assert not [name for name in types["query_root"] if "order" in name or "EFM" in name], types["query_root"]
        assert ask(url, "{ plain { id name } account(order_by: {name: asc}) { name } }") == {"plain": [{"id": 1, "name": "one"}], "account": [{"name": "ann"}, {"name": "bob"}]}
        said = log.read_text()
        for line in ("table public.order-line is left out, for 'order-line' is no GraphQL name", "table public.__EFMigrationsHistory is left out",
                     "columns of public.plain are left out, for these are no GraphQL names: 'odd col', '1st', '__v', 'naïve'",
                     "columns of public.account are left out, for these are no GraphQL names: 'account-id'"):
            assert line in said, said

        # Asked for, each is refused, and the refusal says what to write.
        started = [(start(f"refused{number}", metadata), reason) for number, (metadata, reason) in enumerate(REFUSED)]
        for (server, _, log), reason in started:
            assert server.wait(timeout=60) != 0 and reason in log.read_text(), log.read_text()

        # Given names, they are served.
        server, url, log = start("named", NAMED)
        wait(lambda: server.poll() is not None or http_ok(url + "/readyz"), "server")
        types = sound(url)
        assert types["plain"][:4] == ["id", "name", "odd", "first"], types["plain"]
        assert ask(url, "{ order_line { id plain { odd first } } old_item { id } }") == {"order_line": [{"id": 7, "plain": {"odd": 2, "first": 3}}], "old_item": [{"id": 5}]}
        said = log.read_text()
        assert "'__v', 'naïve'" in said and "constraints of public.order-line cannot be used in on_conflict, for these are no GraphQL names: 'order-line_pkey'" in said, said
        ann = {"x_hasura_role": "user", "x_hasura_user_id": "1"}
        assert ask(url, "{ account { name } card(order_by: {id: asc}) { id owner { name } } plain { odd } }", **ann) == {
            "account": [{"name": "ann"}], "card": [{"id": 10, "owner": {"name": "ann"}}, {"id": 20, "owner": {"name": "ann"}}], "plain": [{"odd": 2}]}
        assert ask(url, "{ account { name } }", **{**ann, "x_hasura_user_id": "2"}) == {"account": [{"name": "bob"}]}
    print("names passed")


if __name__ == "__main__":
    main()
