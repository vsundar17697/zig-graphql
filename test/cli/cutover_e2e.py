"""Cutover rehearsal (G4.08) on a fixture project: v2 and its clients on one
database, the old writer fenced, the converted project and migrated clients
serving the same data, then a restore with nothing of v2 left.

    zig build && python3 test/cli/cutover_e2e.py
"""
import contextlib
import copy
import json
import os
from pathlib import Path
import re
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

# v2 writes as `old_app`, so that login is what gets fenced.
SEED = """
CREATE TABLE todo (id serial PRIMARY KEY, user_id int NOT NULL, title text NOT NULL, done boolean NOT NULL DEFAULT false);
INSERT INTO todo (user_id, title) VALUES (1, 'first'), (2, 'theirs');
GRANT SELECT, INSERT, UPDATE, DELETE ON todo TO old_app;
GRANT USAGE ON SEQUENCE todo_id_seq TO old_app;
"""
OWNED = {"user_id": {"_eq": "X-Hasura-User-Id"}}
QUERIES = [
    {"name": "list", "query": "query list { todo(order_by: {id: asc}) { id title done } }"},
    {"name": "finish", "query": "mutation finish($id: Int!) "
     "{ update_todo_by_pk(pk_columns: {id: $id}, _set: {done: true}) { id done } }"},
]
ENDPOINTS = [{"name": name, "url": url, "methods": [method], "comment": "",
              "definition": {"query": {"collection_name": "app", "query_name": name}}}
             for name, url, method in (("list", "todos", "GET"), ("finish", "todo/:id/done", "PUT"))]
DOCUMENTS = {
    "add.graphql": "mutation add($title: String!) { insert_todo_one(object: {title: $title}) { id user_id title } }",
    "list.graphql": "query mine { todo(order_by: {id: asc}) { id title done } }",
}
SOURCE = {"version": 3, "query_collections": [{"name": "app", "definition": {"queries": QUERIES}}],
          "rest_endpoints": ENDPOINTS, "sources": [{
    "name": "default", "kind": "postgres",
    "configuration": {"connection_info": {"database_url": {"from_env": "APP_DATABASE_URL"}}},
    "tables": [{"table": {"schema": "public", "name": "todo"},
        "select_permissions": [{"role": "user", "permission": {
            "columns": ["id", "user_id", "title", "done"], "filter": OWNED}}],
        "insert_permissions": [{"role": "user", "permission": {
            "columns": ["title"], "check": {}, "set": {"user_id": "x-hasura-user-id"}}}],
        "update_permissions": [{"role": "user", "permission": {
            "columns": ["done"], "filter": OWNED, "check": None}}]}]}]}


def send(method, url, headers, body=None):
    """The status and the JSON answer, or None where there is none."""
    data = None if body is None else json.dumps(body).encode()
    declared = dict(headers, **({"content-type": "application/json"} if data or method == "POST" else {}))
    request = urllib.request.Request(url, data=data, method=method, headers=declared)
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            text = response.read()
            return response.status, json.loads(text) if text else None
    except urllib.error.HTTPError as error:
        return error.code, None


def main():
    key, password = secrets.token_hex(32), secrets.token_hex(32)
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        net = "pg-gql-cutover-" + uuid.uuid4().hex
        docker("network", "create", net)
        scope.callback(docker, "network", "rm", net)
        containers = []

        def start(*args):
            cid = docker("run", "-d", "--network", net, *args)
            containers.append(cid)
            return cid

        scope.callback(lambda: [docker("rm", "-f", "-v", cid) for cid in containers])

        def database(*args):
            cid = start(*args, "-p", "127.0.0.1::5432",
                        "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + password, POSTGRES)
            wait(lambda: subprocess.run(
                ["docker", "exec", cid, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]
            ).returncode == 0, "database startup")
            return cid

        def psql(container, sql, database="app"):
            return subprocess.run(
                ["docker", "exec", "-i", container, "psql", "-q", "-t", "-A", "-v", "ON_ERROR_STOP=1",
                 "-U", "pggql", "-d", database],
                input=sql, text=True, check=True, capture_output=True, timeout=60).stdout.strip()

        source = database("--network-alias", "fixture")
        psql(source, f"CREATE ROLE old_app LOGIN PASSWORD '{password}'; CREATE DATABASE app", "pggql")
        psql(source, "GRANT CREATE ON DATABASE app TO old_app")
        psql(source, SEED)
        env = dict(FLAGS, HASURA_GRAPHQL_ADMIN_SECRET=key,
                   APP_DATABASE_URL=f"postgres://old_app:{password}@fixture:5432/app",
                   HASURA_GRAPHQL_METADATA_DATABASE_URL=f"postgres://pggql:{password}@fixture:5432/pggql")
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

        def as_user(user):
            return {"x-hasura-admin-secret": key, "x-hasura-role": "user", "x-hasura-user-id": str(user)}

        def rows(container):
            return psql(container, "SELECT json_agg(t ORDER BY id) FROM todo t")

        admin("replace_metadata", {"allow_inconsistent_metadata": False, "metadata": SOURCE})

        # A client of the old service, before the cutover.
        status, answer = send("POST", old_url + "/v1/graphql", as_user(1),
                              {"query": DOCUMENTS["add.graphql"], "variables": {"title": "through v2"}})
        assert status == 200 and "errors" not in answer, answer

        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}

        def settings(container, **extra):
            return dict(clean, PG_GQL_DB_HOST="127.0.0.1", PG_GQL_DB_PORT=port(container, 5432),
                        PG_GQL_DB_USER="pggql", PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app",
                        PG_GQL_ADMIN_SECRET=key, PG_GQL_LISTEN_HOST="127.0.0.1", **extra)

        server, cli = str(ROOT / "zig-out/bin/pg-gql-server"), str(ROOT / "zig-out/bin/pg-gql")
        snapshot = directory / "catalog.json"
        subprocess.run([server], env=settings(source, PG_GQL_EXPORT_SCHEMA_FILE=str(snapshot)), check=True,
                       stderr=subprocess.DEVNULL, timeout=60)
        clients = directory / "clients"
        clients.mkdir()
        for name, text in DOCUMENTS.items():
            (clients / name).write_text(text)

        def convert(name, metadata):
            exported, output = directory / f"{name}.json", directory / name
            exported.write_text(json.dumps(metadata))
            done = subprocess.run([cli, "convert", str(exported), str(snapshot), str(output), "--project", "todos",
                                   "--clients", str(clients), "--isolation", "database"],
                                  capture_output=True, text=True, timeout=60)
            return done.returncode, json.loads(done.stdout), output

        def export():
            return admin("export_metadata", {}, version=2)

        code, report, converted = convert("converted", export())
        assert code == 0, report

        # The source drifting after conversion shows as another identity, and
        # the rehearsed one stops matching until it is converted again.
        admin("pg_drop_update_permission", {"source": "default", "table": "todo", "role": "user"})
        code, drifted, _ = convert("drifted", export())
        assert code != 0 or drifted["semantic_hash"] != report["semantic_hash"], drifted
        admin("replace_metadata", {"allow_inconsistent_metadata": False, "metadata": SOURCE})
        code, again, _ = convert("again", export())
        assert code == 0 and again["semantic_hash"] == report["semantic_hash"], again

        # An event still to be delivered cannot be carried: the cutover stops.
        eventful = copy.deepcopy(export())
        eventful["metadata"]["sources"][0]["tables"][0]["event_triggers"] = [{
            "name": "notify", "webhook": "http://x.invalid", "definition": {"insert": {"columns": "*"}},
            "retry_conf": {"num_retries": 0, "interval_sec": 10, "timeout_sec": 60}}]
        code, refused, output = convert("eventful", eventful)
        assert code == 2 and not output.exists(), refused
        assert any("event_triggers" in e["path"] for e in refused["entries"] if e["class"] == "blocked"), refused

        # Fence the old writer: it cannot sign in again, and is signed out.
        psql(source, "ALTER ROLE old_app NOLOGIN")
        psql(source, "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = 'old_app'")
        fenced = rows(source)
        for attempt in range(3):
            status, answer = send("POST", old_url + "/v1/graphql", as_user(1),
                                  {"query": DOCUMENTS["add.graphql"], "variables": {"title": f"late {attempt}"}})
            assert status != 200 or answer.get("errors"), answer
        assert rows(source) == fenced, rows(source)
        assert psql(source, "SELECT count(*) FROM pg_stat_activity WHERE usename = 'old_app'") == "0"

        targets = directory / "databases.json"
        targets.write_text(json.dumps({"main": {"host": "127.0.0.1", "port": int(port(source, 5432)),
                                                "user": "pggql", "database": "app"}}))
        done = subprocess.run([cli, "setup", str(converted / "project/tenancy.json"), str(targets)],
                              env=dict(clean, PGPASSWORD=password), capture_output=True, text=True, timeout=60)
        assert done.returncode == 0, (done.stdout, done.stderr[-2000:])

        @contextlib.contextmanager
        def serving(container):
            listen = free_port()
            with open(directory / "server.log", "w") as log:
                process = subprocess.Popen(
                    [server], env=settings(container, PG_GQL_LISTEN_PORT=listen,
                                           PG_GQL_METADATA_FILE=str(converted / "project/metadata.json")),
                    stdout=subprocess.DEVNULL, stderr=log)
                try:
                    url = "http://127.0.0.1:" + listen
                    wait(lambda: process.poll() is None and http_ok(url + "/readyz"), "pg-gql startup")
                    yield url
                finally:
                    process.terminate()
                    process.wait(timeout=10)

        routes = {route["from"]: route["to"] for route in report["routes"]}
        assert routes == {"GET /api/rest/todos": "GET /api/v1/todos",
                          "PUT /api/rest/todo/:id/done": "PUT /api/v1/todo/{id}/done"}, routes
        patched = {name: (converted / "clients" / name).read_text() for name in DOCUMENTS}

        def document(url, user, name, variables=None):
            status, answer = send("POST", url + "/v1/graphql", as_user(user),
                                  {"query": patched[name], "variables": variables or {}})
            assert status == 200 and "errors" not in answer, (status, answer)
            return answer["data"]

        def migrated(url, title):
            """Every migrated call once, as its owner and as someone else."""
            added = document(url, 1, "add.graphql", {"title": title})["insert_todo_one"]
            assert added["user_id"] == 1 and added["title"] == title, added
            status, finished = send("PUT", f"{url}/api/v1/todo/{added['id']}/done", as_user(1))
            assert (status, finished) == (200, {"id": added["id"], "done": True}), (status, finished)
            assert send("PUT", f"{url}/api/v1/todo/{added['id']}/done", as_user(2))[0] == 404
            status, listed = send("GET", url + "/api/v1/todos", as_user(1))
            assert status == 200 and listed == document(url, 1, "list.graphql")["todo"], (status, listed)
            return [row["title"] for row in listed]

        with serving(source) as url:
            assert migrated(url, "through pg-gql") == ["first", "through v2", "through pg-gql"]

            # A client nobody migrated is refused everywhere it used to be
            # served, and changes nothing.
            before = rows(source)
            operator = {"x-hasura-admin-secret": key}
            for method, path in (("GET", "/api/rest/todos"), ("PUT", "/api/rest/todo/1/done"),
                                 ("POST", "/v1/query"), ("POST", "/v2/query"), ("POST", "/v1/metadata"),
                                 ("POST", "/v1alpha1/graphql"), ("POST", "/v1beta1/relay"), ("POST", "/v1/relay")):
                body = {"query": patched["add.graphql"], "variables": {"title": "late"}} if method == "POST" else None
                assert send(method, url + path, operator, body)[0] == 404, (method, path)
            # A hash cached from the old service names nothing here.
            status, answer = send("POST", url + "/v1/graphql", as_user(1), {
                "variables": {"title": "stale"},
                "extensions": {"persistedQuery": {"version": 1, "sha256Hash": "0" * 64}}})
            assert "PersistedQueryNotFound" in json.dumps(answer), (status, answer)
            assert rows(source) == before

        # Restore into a new database server, without v2's catalog, with v2 and
        # the database it ran on gone.
        dump = directory / "app.dump"
        with dump.open("wb") as handle:
            subprocess.run(["docker", "exec", source, "pg_dump", "-U", "pggql", "-Fc", "--exclude-schema=hdb_catalog", "app"],
                           check=True, stdout=handle, timeout=120)
        expected = rows(source)
        for container in (hge, source):
            docker("rm", "-f", "-v", container)
            containers.remove(container)
        target = database()
        psql(target, "CREATE DATABASE app", "pggql")
        with dump.open("rb") as handle:
            subprocess.run(["docker", "exec", "-i", target, "pg_restore", "-U", "pggql", "-d", "app",
                            "--no-owner", "--no-privileges", "--exit-on-error"], check=True, stdin=handle, timeout=120)
        assert rows(target) == expected
        assert psql(target, "SELECT count(*) FROM pg_namespace WHERE nspname = 'hdb_catalog'") == "0"
        with serving(target) as url:
            assert migrated(url, "after restore") == ["first", "through v2", "through pg-gql", "after restore"]
        leftovers = re.findall(r"api/rest|APP_DATABASE_URL|hdb_", (converted / "project/metadata.json").read_text())
        assert not leftovers, leftovers
        print("cutover rehearsal passed: old writer fenced, migrated clients served, restored without v2")


if __name__ == "__main__":
    main()
