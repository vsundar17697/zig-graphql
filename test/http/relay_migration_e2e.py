"""Relay migration (G4.04): what a v2 Relay client reads, a migrated client reads
from cursor pages and global IDs, with no Relay route served.

    zig build && python3 test/http/relay_migration_e2e.py
"""
import contextlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request
import uuid

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
from replay import FLAGS, HASURA, POSTGRES, docker, free_port, http_ok, port, post, wait  # noqa: E402
sys.path.insert(0, str(ROOT / "test"))
from bind import bind  # noqa: E402

# Ties and nulls in the sort column, and rows of two owners.
SEED = """
CREATE TABLE album (id int PRIMARY KEY, title text NOT NULL, year int, owner int NOT NULL);
INSERT INTO album SELECT n, 'album ' || n, CASE WHEN n % 5 = 0 THEN NULL ELSE 2000 + n % 3 END,
  CASE WHEN n % 4 = 0 THEN 2 ELSE 1 END FROM generate_series(1, 23) n;
"""
SOURCE = {"version": 3, "sources": [{
    "name": "default", "kind": "postgres",
    "configuration": {"connection_info": {"database_url": {"from_env": "HASURA_GRAPHQL_DATABASE_URL"}}},
    "tables": [{"table": {"schema": "public", "name": "album"}, "select_permissions": [{"role": "user", "permission": {
        "columns": ["id", "title", "year"], "filter": {"owner": {"_eq": "X-Hasura-User-Id"}}}}]}]}]}

# A Relay client's documents: none may be carried over silently.
LEGACY = {
    "page.graphql": "query Page($after: String) { album_connection(first: 5, after: $after) "
                    "{ pageInfo { hasNextPage endCursor } edges { cursor node { ...Row } } } } "
                    "fragment Row on album { id title }",
    "refetch.graphql": "query Refetch($id: ID!) { node(id: $id) { id ... on album { title } } }",
}


def send(url, headers, body=None):
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(url, data=data, headers=dict(headers, **{"content-type": "application/json"}))
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            return response.status, json.loads(response.read())
    except urllib.error.HTTPError as error:
        return error.code, None


def main():
    key = secrets.token_hex(32)
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        net = "pg-gql-relay-" + uuid.uuid4().hex
        docker("network", "create", net)
        scope.callback(docker, "network", "rm", net)

        def start(*args):
            cid = docker("run", "-d", "--network", net, *args)
            scope.callback(docker, "rm", "-f", "-v", cid)
            return cid

        db = start("--network-alias", "fixture", "-p", "127.0.0.1::5432",
                   "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + key, POSTGRES)
        wait(lambda: subprocess.run(
            ["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]
        ).returncode == 0, "database startup")

        def psql(database, sql):
            subprocess.run(["docker", "exec", "-i", db, "psql", "-q", "-v", "ON_ERROR_STOP=1",
                            "-U", "pggql", "-d", database],
                           input=sql, text=True, check=True, stdout=subprocess.DEVNULL, timeout=60)

        for database in ("hge", "zig"):
            psql("pggql", f"CREATE DATABASE {database}")
            psql(database, SEED)
        bind("zig", "127.0.0.1", port(db, 5432), "pggql", key)

        env = dict(FLAGS, HASURA_GRAPHQL_ADMIN_SECRET=key,
                   HASURA_GRAPHQL_DATABASE_URL=f"postgres://pggql:{key}@fixture:5432/hge")
        hge = start("-p", "127.0.0.1::8080",
                    *[item for k, v in env.items() for item in ("-e", f"{k}={v}")], HASURA)
        old_url = "http://127.0.0.1:" + port(hge, 8080)
        wait(lambda: http_ok(old_url + "/healthz"), "Hasura startup")

        def admin(kind, args, **extra):
            response = post(old_url + "/v1/metadata", {"type": kind, "args": args, **extra},
                            {"x-hasura-admin-secret": key})
            if response["status"] != 200:
                raise RuntimeError(f"Hasura {kind} failed: {response}")
            return response["body"]

        admin("replace_metadata", {"allow_inconsistent_metadata": False, "metadata": SOURCE})
        exported = Path(directory) / "export.json"
        exported.write_text(json.dumps(admin("export_metadata", {}, version=2)))

        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        base = dict(clean, PG_GQL_DB_PORT=port(db, 5432), PG_GQL_DB_PASSWORD=key, PG_GQL_DB_NAME="zig",
                    PG_GQL_ADMIN_SECRET=key, PG_GQL_LISTEN_HOST="127.0.0.1", PG_GQL_CURSOR_KEYS="k" * 40)
        snapshot, native = Path(directory) / "catalog.json", Path(directory) / "metadata.json"
        server = str(ROOT / "zig-out/bin/pg-gql-server")
        subprocess.run([server], env=dict(base, PG_GQL_EXPORT_SCHEMA_FILE=str(snapshot)), check=True,
                       stderr=subprocess.DEVNULL, timeout=60)
        cli = str(ROOT / "zig-out/bin/pg-gql")

        # Relay documents stop a conversion, each named with what replaces it.
        clients = Path(directory) / "clients"
        clients.mkdir()
        for name, text in LEGACY.items():
            (clients / name).write_text(text)
        output = Path(directory) / "converted"
        done = subprocess.run([cli, "convert", str(exported), str(snapshot), str(output), "--project", "albums",
                               "--clients", str(clients), "--isolation", "database"],
                              capture_output=True, text=True, timeout=60)
        assert done.returncode == 2 and not output.exists(), done.stdout
        problems = json.loads(done.stdout)["problems"]
        for document, root in (("page.graphql", "album_connection"), ("refetch.graphql", "node")):
            assert any(p.startswith(document) and root in p and "Relay is not served" in p for p in problems), problems

        # The operator adds pages and global IDs to the imported project.
        subprocess.run([cli, "import", str(exported), str(snapshot), str(native)], check=True,
                       capture_output=True, timeout=60)
        project = json.loads(native.read_text())
        project.update(pages=["album"], global_ids=[{"table": "album", "type": "album"}])
        native.write_text(json.dumps(project))
        listen, log = free_port(), open(Path(directory) / "server.log", "w")
        scope.callback(log.close)
        new_url = "http://127.0.0.1:" + listen
        running = []

        def stop():
            while running:
                process = running.pop()
                process.terminate()
                process.wait(timeout=10)

        def serve():
            stop()
            process = subprocess.Popen(
                [server], env=dict(base, PG_GQL_METADATA_FILE=str(native), PG_GQL_LISTEN_PORT=listen),
                stdout=subprocess.DEVNULL, stderr=log)
            running.append(process)
            wait(lambda: process.poll() is None and http_ok(new_url + "/readyz"), "pg-gql startup")

        scope.callback(stop)
        serve()

        for path in ("/v1beta1/relay", "/v1/relay"):
            assert send(new_url + path, {"x-hasura-admin-secret": key}, {"query": "{ __typename }"})[0] == 404, path

        def as_user(user):
            return {"x-hasura-admin-secret": key, "x-hasura-role": "user", "x-hasura-user-id": str(user)}

        def ask(url, user, query, variables):
            status, body = send(url, as_user(user), {"query": query, "variables": variables})
            assert status in (200, 400), (status, url, query)
            return body

        def relay(user, order, arguments, variables):
            answer = ask(old_url + "/v1beta1/relay", user,
                         f"query($n: Int!, $c: String) {{ album_connection({arguments}, order_by: {order}) "
                         "{ pageInfo { hasNextPage hasPreviousPage startCursor endCursor } "
                         "edges { node { id title year } } } }", variables)
            return answer["data"]["album_connection"]

        def native_page(user, order, arguments, variables):
            answer = ask(new_url + "/v1/graphql", user,
                         f"query($n: Int!, $c: String) {{ album_page({arguments}, order_by: {order}) "
                         "{ items { globalId title year } nextCursor previousCursor } }", variables)
            return answer["data"]["album_page"]

        def walk(fetch, user, order, forward):
            """Every page, each as its (title, year) pairs, and the IDs by title."""
            pages, ids, cursor = [], {}, None
            arguments = "first: $n, after: $c" if forward else "last: $n, before: $c"
            for _ in range(30):
                page = fetch(user, order, arguments, {"n": 4, "c": cursor})
                if fetch is relay:
                    rows = [edge["node"] for edge in page["edges"]]
                    info = page["pageInfo"]
                    more = info["hasNextPage" if forward else "hasPreviousPage"]
                    cursor = info["endCursor" if forward else "startCursor"]
                    ids.update({row["title"]: row["id"] for row in rows})
                else:
                    rows = page["items"]
                    cursor = page["nextCursor" if forward else "previousCursor"]
                    more = cursor is not None
                    ids.update({row["title"]: row["globalId"] for row in rows})
                if rows:
                    pages.append([(row["title"], row["year"]) for row in rows])
                if not more:
                    return pages, ids
            raise AssertionError("paging did not end")

        def listed(user, order):
            """v2's ordinary list, which is what the pages have to add up to."""
            answer = ask(old_url + "/v1/graphql", user, f"query {{ album(order_by: {order}) {{ title year }} }}", {})
            return [(row["title"], row["year"]) for row in answer["data"]["album"]]

        compared, ids = 0, {}
        for user in (1, 2):
            for order, nullable in (("{id: asc}", False), ("{title: desc}", False),
                                    ("[{year: asc}, {id: asc}]", True), ("[{year: desc}, {id: desc}]", True)):
                truth = listed(user, order)
                assert len(truth) == (18 if user == 1 else 5), (user, len(truth))
                for forward in (True, False):
                    new, new_ids = walk(native_page, user, order, forward)
                    rows = [row for page in (new if forward else new[::-1]) for row in page]
                    assert rows == truth, (user, order, forward, rows, truth)
                    compared += len(new)
                    # v2's own Relay paging loses rows whose sort value is null,
                    # so it can only be held to a sort over values.
                    if not nullable:
                        old, old_ids = walk(relay, user, order, forward)
                        assert old == new, (user, order, forward, old, new)
                        ids[user] = (old_ids, new_ids)

        # Refetch: the same object by each engine's own ID, and only for its owner.
        refetched = 0
        for owner, other in ((1, 2), (2, 1)):
            old_ids, new_ids = ids[owner]
            for title in sorted(old_ids):
                for user in (owner, other):
                    old = ask(old_url + "/v1beta1/relay", user,
                              "query($id: ID!) { node(id: $id) { ... on album { title year } } }", {"id": old_ids[title]})
                    old = (old.get("data") or {}).get("node")
                    new = ask(new_url + "/v1/graphql", user,
                              "query($id: String!) { album_by_global_id(globalId: $id) { title year } }", {"id": new_ids[title]})
                    new = new["data"]["album_by_global_id"]
                    status, rest = send(f"{new_url}/api/v1/objects/{new_ids[title]}?fields=title,year", as_user(user))
                    assert old == new and (old is None) == (user != owner), (title, user, old, new)
                    assert (status, rest) == ((200, new) if user == owner else (404, None)), (title, user, status, rest)
                    refetched += 1

        # A client that reconnects to a restarted server carries on where it was.
        first = native_page(1, "{id: asc}", "first: $n, after: $c", {"n": 4, "c": None})
        serve()
        second = native_page(1, "{id: asc}", "first: $n, after: $c", {"n": 4, "c": first["nextCursor"]})
        assert [row["title"] for row in second["items"]] == [title for title, _ in listed(1, "{id: asc}")[4:8]], second
        again = native_page(1, "{id: asc}", "first: $n, after: $c", {"n": 4, "c": None})
        assert again["items"] == first["items"], (first, again)

        # What a client cached from v2 does not resolve: it starts again.
        stale_id = ids[1][0]["album 1"]
        answer = ask(new_url + "/v1/graphql", 1,
                     "query($id: String!) { album_by_global_id(globalId: $id) { title } }", {"id": stale_id})
        assert "invalid-global-id" in json.dumps(answer), answer
        stale = relay(1, "{id: asc}", "first: $n, after: $c", {"n": 4, "c": None})["pageInfo"]["endCursor"]
        answer = ask(new_url + "/v1/graphql", 1,
                     "query($c: String) { album_page(first: 4, after: $c) { items { title } } }", {"c": stale})
        assert "invalid-cursor" in json.dumps(answer), answer
        print(f"relay migration e2e passed: {compared} pages add up to v2's rows; {refetched} refetches agree")


if __name__ == "__main__":
    main()
