"""Cursor pages (G3.20): a fixed dataset with ties and nulls walked both ways
over GraphQL and REST, and every way a cursor or a page request can be wrong.

    zig build && python3 test/http/pages_e2e.py
"""
import contextlib
import json
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
import replay  # noqa: E402

# Few distinct values, so most rows tie, and nulls in both sort columns.
SEED = """
CREATE TABLE item (id int PRIMARY KEY, grp text, score bigint, owner int NOT NULL, secret text);
INSERT INTO item SELECT n,
  CASE WHEN n % 5 = 0 THEN NULL ELSE 'g' || (n % 3) END,
  CASE WHEN n % 4 = 0 THEN NULL ELSE 9223372036854775000 + (n % 2) END,
  CASE WHEN n <= 23 THEN 1 ELSE 2 END, 's' || n FROM generate_series(1, 30) n;
CREATE TABLE line (a int, b int, note text, PRIMARY KEY (a, b));
INSERT INTO line SELECT a, b, 'n' FROM generate_series(1, 3) a, generate_series(1, 3) b;
CREATE TABLE free (name text);
"""
GRANT = {"collection": "item", "columns": ["id", "grp", "score"], "predicate": {"owner": {"_eq": {"session": "x-hasura-user-id"}}}}
METADATA = {"version": 1, "tables": ["item", "line"], "pages": ["item", "line"], "roles": [
    {"name": "user", "select": [GRANT]},
    {"name": "capped", "select": [dict(GRANT, limit=2)]},
    {"name": "narrow", "select": [{"collection": "item", "columns": ["grp"], "predicate": {}}]},
    # Sees every id, and `score` only up to 10.
    {"name": "ids", "select": [{"collection": "item", "columns": ["id", "grp"], "predicate": {"owner": {"_eq": 1}}}]},
    {"name": "low", "select": [{"collection": "item", "columns": ["id", "score"], "predicate": {"id": {"_lte": 10}}}]}],
    "inherited_roles": [{"name": "both", "roles": ["ids", "low"]}]}
OLD, NEW = "old-cursor-key-" + "o" * 32, "new-cursor-key-" + "n" * 32
ORDERS = [[], [{"grp": "asc"}], [{"grp": "desc"}], [{"grp": "asc_nulls_first"}, {"score": "desc_nulls_last"}],
          [{"score": "asc"}, {"grp": "desc_nulls_last"}], [{"id": "desc"}]]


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
        metadata = Path(directory) / "metadata.json"
        metadata.write_text(json.dumps(METADATA))
        base = {"PG_GQL_DB_HOST": "127.0.0.1", "PG_GQL_DB_PORT": database_port, "PG_GQL_DB_USER": "pggql",
                "PG_GQL_DB_PASSWORD": password, "PG_GQL_DB_NAME": "pggql", "PG_GQL_ADMIN_SECRET": secret,
                "PG_GQL_METADATA_FILE": str(metadata), "PG_GQL_LISTEN_HOST": "127.0.0.1"}
        servers = []

        def serve(refusal=None, **extra):
            for process in servers:
                process.terminate()
                process.wait(timeout=10)
            servers.clear()
            listen = replay.free_port()
            log = Path(directory) / "server.log"
            with log.open("w") as sink:
                process = subprocess.Popen([str(ROOT / "zig-out/bin/pg-gql-server")], stdout=sink, stderr=sink,
                                           env={**base, "PG_GQL_LISTEN_PORT": listen, **extra})
            servers.append(process)
            url = "http://127.0.0.1:" + listen
            replay.wait(lambda: process.poll() is not None or replay.http_ok(url + "/readyz"), "server")
            if refusal:
                assert process.poll() is not None and refusal in log.read_text(), (refusal, log.read_text())
            else:
                assert process.poll() is None, log.read_text()
            return url

        scope.callback(lambda: [process.terminate() for process in servers])
        serve(refusal="CursorKeyRequired")
        serve(refusal="CursorKeyTooShort", PG_GQL_CURSOR_KEYS="short")
        serve(refusal="CursorKeyRequired", PG_GQL_CURSOR_KEYS=",")
        url = serve(PG_GQL_CURSOR_KEYS=OLD)

        def headers(role="user", user=1):
            return {"x-hasura-admin-secret": secret, **({"x-hasura-role": role} if role else {}),
                    "x-hasura-user-id": str(user)}

        def graphql(query, variables=None, role="user", user=1):
            request = urllib.request.Request(url + "/v1/graphql", json.dumps({"query": query, "variables": variables}).encode(),
                                             {"Content-Type": "application/json", **headers(role, user)})
            with urllib.request.urlopen(request, timeout=15) as response:
                return json.load(response)

        def rest(table, parameters, role="user", user=1, method="GET"):
            query = urllib.parse.urlencode({k: v if isinstance(v, str) else json.dumps(v) for k, v in parameters.items()})
            request = urllib.request.Request(f"{url}/api/v1/pages/{table}?{query}", headers=headers(role, user), method=method)
            try:
                with urllib.request.urlopen(request, timeout=15) as response:
                    return response.status, json.loads(response.read() or b"null"), response.headers
            except urllib.error.HTTPError as error:
                return error.code, json.loads(error.read()), error.headers

        def page(table="item", columns="id", order=None, where=None, role="user", user=1, **window):
            arguments = {"order_by": order or None, "where": where, **window}
            used = {k: v for k, v in arguments.items() if v is not None}
            kinds = {"order_by": f"[{table}_order_by!]", "where": f"{table}_bool_exp", "first": "Int", "last": "Int",
                     "after": "String", "before": "String"}
            declared = ",".join(f"${k}:{kinds[k]}" for k in used)
            passed = ",".join(f"{k}:${k}" for k in used)
            answer = graphql(f"query({declared}){{ {table}_page({passed}) {{ items {{ {columns} }} nextCursor previousCursor }} }}",
                             used, role, user)
            if "errors" in answer:
                return answer["errors"][0]["extensions"]["code"]
            return answer["data"][table + "_page"]

        def walk(fetch, forward=True, size=3, **arguments):
            """Every row, following cursors from one end to the other."""
            rows, cursor, pages = [], None, 0
            while True:
                window = {"first" if forward else "last": size}
                if cursor:
                    window["after" if forward else "before"] = cursor
                answer = fetch(**window, **arguments)
                assert isinstance(answer, dict), answer
                rows = rows + answer["items"] if forward else answer["items"] + rows
                behind = answer["previousCursor" if forward else "nextCursor"]
                assert (behind is None) == (pages == 0), (pages, answer)
                cursor = answer["nextCursor" if forward else "previousCursor"]
                pages += 1
                if cursor is None:
                    return rows
                assert len(answer["items"]) == size and pages < 100, answer

        def expected(order, table="item", columns="id", key=("id",), **who):
            spelled = order + [{column: "asc"} for column in key if not any(column in part for part in order)]
            return graphql(f"query($o:[{table}_order_by!]){{ {table}(order_by:$o) {{ {columns} }} }}", {"o": spelled}, **who)["data"][table]

        def over_rest(table="item", columns="id", order=None, where=None, role="user", user=1, **window):
            parameters = {"fields": columns.replace(" ", ","), **window}
            if order:
                parameters["order_by"] = order
            if where:
                parameters["where"] = where
            status, body, _ = rest(table, parameters, role, user)
            assert status == 200, (status, body)
            return body

        # Both directions, both transports, against the one unpaged answer.
        for order in ORDERS:
            truth = expected(order, columns="id grp score")
            assert len(truth) == 23, truth
            for size in (1, 3, 7, 23, 50):
                for forward in (True, False):
                    assert walk(page, forward, size, order=order, columns="id grp score") == truth, (order, size, forward)
            for forward in (True, False):
                assert walk(over_rest, forward, 4, order=order, columns="id grp score") == truth, (order, forward)
        composite = expected([{"a": "desc"}], "line", "a b", ("a", "b"), role=None)
        assert walk(page, True, 2, table="line", columns="a b", order=[{"a": "desc"}], role=None) == composite
        assert walk(page, False, 4, table="line", columns="a b", order=[{"a": "desc"}], role=None) == composite

        # Aliases, fragments, several roots and introspection keep their places.
        answer = graphql("""query { b: item_page(first: 1) { __typename rows: items { ...f } more: nextCursor }
            __type(name: "item_page") { fields { name } } item(limit: 1, order_by: {id: asc}) { id }
            a: item_page(last: 1) { items { id } } } fragment f on item { key: id __typename }""")
        assert "errors" not in answer, answer
        data = answer["data"]
        assert list(data) == ["b", "__type", "item", "a"] and list(data["b"]) == ["__typename", "rows", "more"], data
        assert data["b"]["__typename"] == "item_page" and data["b"]["rows"] == [{"key": 1, "__typename": "item"}], data
        assert [f["name"] for f in data["__type"]["fields"]] == ["items", "nextCursor", "previousCursor"], data
        assert data["a"]["items"] == [{"id": 23}] and data["b"]["more"], data
        assert page(first=1, columns="_pggql_key_0: grp") == "invalid-page"
        assert page(first=1, role="narrow", columns="grp") in ("validation-failed", "access-denied")

        # A cursor is a position, so REST and GraphQL take each other's.
        start = page(first=5, order=[{"grp": "asc"}])
        status, continued, sent = rest("item", {"first": "5", "order_by": [{"grp": "asc"}], "after": start["nextCursor"], "fields": "id"})
        assert status == 200 and continued["items"] == expected([{"grp": "asc"}])[5:10], continued
        assert sent["cache-control"] == "no-store" and sent["content-type"] == "application/json"
        # A cursor signs when it expires, to the second, so the same page asked a moment
        # later carries other bytes: the rows are the same, and each side takes the other's.
        time.sleep(1.1)
        same = page(first=5, order=[{"grp": "asc"}], after=start["nextCursor"])
        assert same["items"] == continued["items"], (same, continued)
        ids = [{"id": row["id"]} for row in expected([{"grp": "asc"}])[10:15]]
        assert page(first=5, order=[{"grp": "asc"}], after=continued["nextCursor"])["items"] == ids
        status, further, _ = rest("item", {"first": "5", "order_by": [{"grp": "asc"}], "after": same["nextCursor"], "fields": "id"})
        assert status == 200 and further["items"] == ids, further
        # Without `fields`, the role's columns and no others.
        status, body, _ = rest("item", {"first": "1"})
        assert status == 200 and sorted(body["items"][0]) == ["grp", "id", "score"], body

        # A filter, an empty result, and a page past the end.
        assert [r["id"] for r in walk(page, True, 2, where={"grp": {"_eq": "g1"}})] == \
            [r["id"] for r in expected([]) if r["id"] % 3 == 1 and r["id"] % 5]
        assert page(first=3, where={"id": {"_gt": 1000}}) == {"items": [], "nextCursor": None, "previousCursor": None}

        # The boundary row may go: the position stays.
        first = page(first=4)
        psql(f"DELETE FROM item WHERE id = {first['items'][-1]['id']}")
        assert page(first=3, after=first["nextCursor"])["items"] == [{"id": 5}, {"id": 6}, {"id": 7}]
        psql("INSERT INTO item VALUES (4, 'g1', NULL, 1, 's4')")

        cursor = start["nextCursor"]
        order = [{"grp": "asc"}]
        body = cursor.split(".")[1]
        swapped = cursor.replace(body, body[:-4] + ("AAAA" if body[-4:] != "AAAA" else "BBBB"))
        for wrong in ("not-a-cursor", swapped, cursor[:-2], cursor + "A"):
            assert page(first=5, order=order, after=wrong) == "invalid-cursor", wrong
        # Another caller, role, filter, order or table is another question.
        assert page(first=5, order=order, after=cursor, user=2) == "invalid-cursor"
        assert page(first=5, order=order, after=cursor, role="capped") == "invalid-cursor"
        assert page(first=5, order=order, after=cursor, role=None) == "invalid-cursor"
        assert page(first=5, order=order, after=cursor, where={"id": {"_gt": 0}}) == "invalid-cursor"
        assert page(first=5, order=[{"grp": "desc"}], after=cursor) == "invalid-cursor"
        assert page(table="line", columns="a", first=5, after=cursor, role=None) == "invalid-cursor"

        for window in ({}, {"first": 0}, {"first": 1001}, {"first": -1}, {"first": 1, "last": 1},
                       {"first": 1, "before": cursor}, {"last": 1, "after": cursor}):
            assert page(order=order, **window) == "invalid-page", window
            status, body, _ = rest("item", {**{k: str(v) for k, v in window.items()}, "order_by": order})
            assert status == 400 and body["code"] == "invalid_page", (window, status, body)
        # An order the role may not use, or that gives no stable position.
        for bad in ([{"secret": "asc"}], [{"owner": "asc"}], [{"nothing": "asc"}], [{"id": "sideways"}]):
            assert page(first=1, order=bad) in ("validation-failed", "access-denied", "invalid-page"), bad
        assert page(first=1, order=[{"id": "asc"}, {"id": "desc"}]) == "invalid-page"
        for parameters, status in (({"first": "x"}, 400), ({"first": "1", "nope": "1"}, 400), ({"first": "1", "first_": "1"}, 400),
                                   ({"first": "1", "fields": "id){x"}, 400), ({"first": "1", "fields": "secret"}, 400),
                                   ({"first": "1", "where": "{"}, 400)):
            got, body, _ = rest("item", parameters)
            assert got == status and body["type"] == "about:blank", (parameters, got, body)
        # A role that cannot read the key has no pages; unlisted tables have none.
        assert rest("item", {"first": "1"}, role="narrow")[0] in (400, 403)
        assert rest("free", {"first": "1"}, role=None)[0] == 404
        status, body, sent = rest("item", {"first": "1"}, method="POST")
        assert status == 405 and sent["allow"] == "GET, HEAD, OPTIONS", (status, body)
        assert rest("item", {"first": "1"}, role="user", user="x")[0] in (400, 403)

        # A column hidden on some rows sorts as the null the caller is shown.
        for hidden in ([{"score": "asc"}], [{"score": "desc"}], [{"score": "asc_nulls_first"}]):
            truth = expected(hidden, columns="id score", role="both")
            assert [row["score"] for row in truth].count(None) > 10, truth
            for forward in (True, False):
                assert walk(page, forward, 4, order=hidden, columns="id score", role="both") == truth, (hidden, forward)

        # A role's row limit shortens the page and the walk still finishes.
        rows, cursor = [], None
        for _ in range(40):
            answer = page(role="capped", first=5, **({"after": cursor} if cursor else {}))
            assert len(answer["items"]) <= 2, answer
            rows += answer["items"]
            cursor = answer["nextCursor"]
            if cursor is None:
                break
        assert rows == expected([])

        # A sort value too long to travel back is refused, not handed out.
        psql("INSERT INTO item VALUES (100, repeat('z', 9000), NULL, 1, 'x')")
        assert page(first=1, order=[{"grp": "desc_nulls_last"}]) == "invalid-page"
        assert page(first=1, order=[{"id": "desc"}], columns="id")["items"] == [{"id": 100}]
        psql("DELETE FROM item WHERE id = 100")

        # Rotation: the new key signs, the old verifies while it is listed.
        held = page(first=5, order=order)["nextCursor"]
        url = serve(PG_GQL_CURSOR_KEYS=NEW + "," + OLD)
        assert page(first=5, order=order, after=held)["items"] == continued["items"]
        fresh = page(first=5, order=order)["nextCursor"]
        url = serve(PG_GQL_CURSOR_KEYS=NEW)
        assert page(first=5, order=order, after=held) == "invalid-cursor"
        assert page(first=5, order=order, after=fresh)["items"] == continued["items"]
        url = serve(PG_GQL_CURSOR_KEYS=NEW, PG_GQL_CURSOR_TTL_SECONDS="1")
        brief = page(first=5, order=order)["nextCursor"]
        time.sleep(2.1)
        assert page(first=5, order=order, after=brief) == "expired-cursor"
        status, body, _ = rest("item", {"first": "5", "order_by": order, "after": brief})
        assert status == 400 and body["code"] == "expired_cursor", body
    print("pages e2e passed")


if __name__ == "__main__":
    main()
