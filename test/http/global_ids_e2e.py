"""Global IDs (G3.19): one object refetched by its ID over GraphQL and REST,
the same ID from every way of reading it and through renames, and every ID
that must not resolve.

    zig build && python3 test/http/global_ids_e2e.py
"""
import base64
import contextlib
import json
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
import replay  # noqa: E402

SEED = """
CREATE TABLE shop (region text, number bigint, owner int NOT NULL, name text, PRIMARY KEY (region, number));
INSERT INTO shop VALUES ('north', 9223372036854775807, 1, 'it''s "a" shop'), ('south', 2, 2, 'other');
CREATE TABLE item (id int PRIMARY KEY, owner int NOT NULL, region text, number bigint,
  FOREIGN KEY (region, number) REFERENCES shop);
INSERT INTO item SELECT n, 1, 'north', 9223372036854775807 FROM generate_series(1, 3) n;
INSERT INTO item VALUES (4, 2, 'south', 2);
CREATE VIEW item_view AS SELECT * FROM item;
CREATE FUNCTION shop_label(s shop) RETURNS text LANGUAGE sql STABLE AS $$ SELECT upper(s.name) $$;
"""
OWNED = {"owner": {"_eq": {"session": "x-hasura-user-id"}}}


def metadata(item="item", columns=None, types=None):
    return {"version": 1, "tables": [item, "shop"], "pages": [item],
            "functions": [], "computed_fields": [{"source": "shop", "name": "label", "function": "shop_label"}],
            "column_names": columns or {},
            "relationships": [{"source": item, "name": "shop", "target": "shop", "kind": "object",
                               "columns": [{"source": "region", "target": "region"}, {"source": "number", "target": "number"}]}],
            "global_ids": types or [{"table": item, "type": "item"}, {"table": "shop", "type": "shop"}],
            "roles": [
                {"name": "user", "select": [
                    {"collection": item, "columns": ["id", "region", "number"], "predicate": OWNED, "relationships": ["shop"]},
                    {"collection": "shop", "columns": ["region", "number", "name"], "predicate": OWNED}]},
                # Reads half a key, so has no ID to give.
                {"name": "partial", "select": [{"collection": "shop", "columns": ["region", "name"], "predicate": {}}]},
                # Sees every name, and the key only of its own shop.
                {"name": "names", "select": [{"collection": "shop", "columns": ["name", "label"], "predicate": {}}]},
                {"name": "keys", "select": [{"collection": "shop", "columns": ["region", "number"], "predicate": OWNED}]}],
            "inherited_roles": [{"name": "composed", "roles": ["names", "keys"]}]}


def forge(*parts, codec="g1."):
    return codec + base64.urlsafe_b64encode(json.dumps(list(parts)).encode()).decode().rstrip("=")


def main():
    password, secret = secrets.token_hex(32), secrets.token_hex(32)
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        db = replay.docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                           "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(replay.docker, "rm", "-f", "-v", db)
        replay.wait(lambda: subprocess.run(
            ["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0,
            "database startup")

        def psql(sql):
            return subprocess.run(["docker", "exec", db, "psql", "-qtA", "-v", "ON_ERROR_STOP=1", "-U", "pggql", "-c", sql],
                                  check=True, capture_output=True, text=True).stdout.strip()

        psql(SEED)
        database_port = replay.port(db, 5432)
        replay.bind("pggql", "127.0.0.1", database_port, "pggql", password)
        config = Path(directory) / "metadata.json"
        servers = []

        def serve(document, refusal=None):
            for process in servers:
                process.terminate()
                process.wait(timeout=10)
            servers.clear()
            config.write_text(json.dumps(document))
            listen = replay.free_port()
            log = Path(directory) / "server.log"
            with log.open("w") as sink:
                process = subprocess.Popen([str(ROOT / "zig-out/bin/pg-gql-server")], stdout=sink, stderr=sink, env={
                    "PG_GQL_DB_HOST": "127.0.0.1", "PG_GQL_DB_PORT": database_port, "PG_GQL_DB_USER": "pggql",
                    "PG_GQL_DB_PASSWORD": password, "PG_GQL_DB_NAME": "pggql", "PG_GQL_ADMIN_SECRET": secret,
                    "PG_GQL_METADATA_FILE": str(config), "PG_GQL_LISTEN_HOST": "127.0.0.1",
                    "PG_GQL_LISTEN_PORT": listen, "PG_GQL_CURSOR_KEYS": "k" * 40})
            servers.append(process)
            url = "http://127.0.0.1:" + listen
            replay.wait(lambda: process.poll() is not None or replay.http_ok(url + "/readyz"), "server")
            if refusal:
                assert process.poll() is not None and refusal in log.read_text(), (refusal, log.read_text())
            else:
                assert process.poll() is None, log.read_text()
            return url

        scope.callback(lambda: [process.terminate() for process in servers])

        # Only a table with a key, under names that are each used once.
        serve({"version": 1, "tables": ["item_view"], "global_ids": [{"table": "item_view", "type": "view"}]},
              refusal="UnidentifiableTable")
        serve(metadata(types=[{"table": "nothing", "type": "x"}]), refusal="UnidentifiableTable")
        serve(metadata(types=[{"table": "item", "type": "same"}, {"table": "shop", "type": "same"}]), refusal="InvalidIdentity")
        serve(metadata(types=[{"table": "item", "type": "it'em"}]), refusal="InvalidIdentity")
        url = serve(metadata())

        def headers(role="user", user=1):
            return {"x-hasura-admin-secret": secret, **({"x-hasura-role": role} if role else {}),
                    "x-hasura-user-id": str(user)}

        def graphql(query, variables=None, role="user", user=1):
            request = urllib.request.Request(url + "/v1/graphql", json.dumps({"query": query, "variables": variables}).encode(),
                                             {"Content-Type": "application/json", **headers(role, user)})
            with urllib.request.urlopen(request, timeout=15) as response:
                return json.load(response)

        def data(*args, **kwargs):
            answer = graphql(*args, **kwargs)
            assert "errors" not in answer, answer
            return answer["data"]

        def lookup(table, gid, columns="globalId", role="user", user=1):
            answer = graphql(f"query($id:String!){{ {table}_by_global_id(globalId:$id) {{ {columns} }} }}",
                             {"id": gid}, role, user)
            if "errors" in answer:
                return answer["errors"][0]["extensions"]["code"]
            return answer["data"][table + "_by_global_id"]

        def rest(gid, fields=None, role="user", user=1, method="GET"):
            suffix = f"?fields={fields}" if fields else ""
            request = urllib.request.Request(f"{url}/api/v1/objects/{urllib.parse.quote(gid, safe='')}{suffix}",
                                             headers=headers(role, user), method=method)
            try:
                with urllib.request.urlopen(request, timeout=15) as response:
                    return response.status, json.loads(response.read() or b"null"), response.headers
            except urllib.error.HTTPError as error:
                return error.code, json.loads(error.read()), error.headers

        # The same ID by list, key, relationship, page and lookup.
        listed = data("{ item(order_by:{id:asc}) { id globalId shop { globalId number } } }")["item"]
        first, shop = listed[0]["globalId"], listed[0]["shop"]["globalId"]
        assert first.startswith("g1.") and len({row["globalId"] for row in listed}) == 3, listed
        assert data("{ item_by_pk(id:1) { globalId } }")["item_by_pk"]["globalId"] == first
        assert data("{ item_page(first:1) { items { globalId } } }")["item_page"]["items"] == [{"globalId": first}]
        assert data("{ shop { globalId } }")["shop"] == [{"globalId": shop}]
        assert json.loads(base64.urlsafe_b64decode(first[3:] + "==")) == ["item", "", 1], first
        assert json.loads(base64.urlsafe_b64decode(shop[3:] + "==")) == ["shop", "", "north", 9223372036854775807], shop
        # A filter and an order treat it as a column.
        assert data("query($id:String){ item(where:{globalId:{_eq:$id}}) { id } }", {"id": first})["item"] == [{"id": 1}]

        # Refetched, by both APIs.
        row = lookup("item", first, "__typename globalId id shop { name }")
        assert row == {"__typename": "item", "globalId": first, "id": 1, "shop": {"name": 'it\'s "a" shop'}}, row
        assert lookup("shop", shop, "region number") == {"region": "north", "number": 9223372036854775807}
        status, body, sent = rest(first)
        assert status == 200 and body == {"id": 1, "region": "north", "number": 9223372036854775807, "globalId": first}, body
        assert sent["cache-control"] == "no-store", sent
        assert rest(shop, "name,globalId")[1] == {"name": 'it\'s "a" shop', "globalId": shop}
        answer = data("""query($a:String!,$b:String!){ b: shop_by_global_id(globalId:$b) { number }
            item(limit:1, order_by:{id:asc}) { id } a: item_by_global_id(globalId:$a) { id } }""", {"a": first, "b": shop})
        assert list(answer) == ["b", "item", "a"] and answer["a"] == {"id": 1}, answer

        # Writes answer with it too.
        made = data("mutation { insert_item_one(object:{id:10, owner:1}) { globalId } }", role=None)["insert_item_one"]["globalId"]
        many = data("mutation { insert_item(objects:[{id:11, owner:1}]) { returning { globalId id } } }", role=None)
        assert lookup("item", made, "id") == {"id": 10} and lookup("item", many["insert_item"]["returning"][0]["globalId"], "id") == {"id": 11}
        changed = data("mutation { update_item(where:{id:{_eq:10}}, _set:{owner:1}) { returning { globalId } } }", role=None)
        assert changed["update_item"]["returning"] == [{"globalId": made}], changed
        narrowed = data("mutation($id:String){ update_item(where:{globalId:{_eq:$id}}, _set:{owner:1}) { affected_rows returning { id } } }",
                        {"id": made}, role=None)["update_item"]
        assert narrowed == {"affected_rows": 1, "returning": [{"id": 10}]}, narrowed
        by_key = data("mutation { delete_item_by_pk(id:11) { globalId } }", role=None)["delete_item_by_pk"]["globalId"]
        assert lookup("item", by_key, "id", role=None) is None
        data("mutation { delete_item(where:{id:{_eq:10}}) { affected_rows } }", role=None)

        # Gone, or not the caller's: the same answer.
        assert lookup("item", made) is None and rest(made)[0] == 404
        other = data("{ item { globalId } }", user=2)["item"][0]["globalId"]
        assert lookup("item", other) is None and rest(other)[0] == 404
        assert lookup("item", other, "id", user=2) == {"id": 4} and rest(other, user=2)[0] == 200

        # Another type, tenant, codec or shape, or a key its column cannot hold.
        for wrong in (shop, forge("item", "acme", 1), forge("item", "", 1, codec="g0."), forge("item", "", 1, 2),
                      forge("item", ""), forge("item", "", "one"), forge("other", "", 1), "nonsense", ""):
            assert lookup("item", wrong) == "invalid-global-id", (wrong, graphql("query($id:String!){ item_by_global_id(globalId:$id) { id } }", {"id": wrong}))
        for wrong in (forge("item", "acme", 1), forge("item", "", "one"), forge("other", "", 1), "nonsense"):
            status, body, _ = rest(wrong)
            assert status == 400 and body["code"] == "invalid_global_id", (wrong, status, body)
        assert rest(first, "owner")[0] in (400, 403)
        assert rest(first, "id){x")[1]["code"] == "invalid_parameters"
        status, body, sent = rest(first, method="DELETE")
        assert status == 405 and sent["allow"] == "GET, HEAD, OPTIONS", (status, body)

        # A role that cannot read the whole key has no ID and no lookup.
        assert "errors" in graphql("{ shop { globalId } }", role="partial")
        assert lookup("shop", shop, "name", role="partial") in ("validation-failed", "access-denied")
        assert rest(shop, role="partial")[0] in (400, 403)
        # Composed of a role that sees names and one that sees keys: the ID
        # shows where the key does.
        rows = data("{ shop(order_by:{name:asc}) { name region globalId label } }", role="composed")["shop"]
        assert [row.pop("label") for row in rows] == ['IT\'S "A" SHOP', "OTHER"], rows
        assert rows == [{"name": 'it\'s "a" shop', "region": "north", "globalId": shop},
                        {"name": "other", "region": None, "globalId": None}], rows

        # Renamed: the table, then a key column. The type keeps the ID.
        psql("DROP VIEW item_view; ALTER TABLE item RENAME TO product; ALTER TABLE shop RENAME COLUMN number TO code")
        renamed = metadata("product", columns={"shop": {"code": "number"}},
                           types=[{"table": "product", "type": "item"}, {"table": "shop", "type": "shop"}])
        url = serve(renamed)
        assert lookup("product", first, "id globalId") == {"id": 1, "globalId": first}
        assert lookup("shop", shop, "globalId number") == {"globalId": shop, "number": 9223372036854775807}
        assert rest(first)[1]["globalId"] == first
        # A replaced type name: new IDs carry it, old ones still resolve.
        renamed["global_ids"][0] = {"table": "product", "type": "product", "aliases": ["item"]}
        url = serve(renamed)
        now = data("{ product_by_pk(id:1) { globalId } }")["product_by_pk"]["globalId"]
        assert now != first and lookup("product", first, "globalId") == {"globalId": now} == lookup("product", now, "globalId")
        assert rest(first)[1]["globalId"] == now
    print("global ids e2e passed")


if __name__ == "__main__":
    main()
