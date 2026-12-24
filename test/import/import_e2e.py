"""Import what Hasura v2 exports, then compare the two engines (G2.01).

A two-table owner-scoped project is applied to the pinned Hasura, exported,
converted with `pg-gql import` and served by pg-gql from its own copy of the
database. Two users run the same reads and writes on both; responses and final
rows must agree.

    zig build && python3 test/import/import_e2e.py
"""
import contextlib
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import uuid

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
from replay import FLAGS, HASURA, POSTGRES, docker, free_port, http_ok, port, post, wait  # noqa: E402
sys.path.insert(0, str(ROOT / "test"))
from bind import bind  # noqa: E402

SEED = """
CREATE TABLE account (id integer PRIMARY KEY, name text NOT NULL);
CREATE TABLE todo (id integer PRIMARY KEY, user_id integer NOT NULL REFERENCES account, title text NOT NULL,
  done boolean NOT NULL DEFAULT false);
INSERT INTO account VALUES (1, 'ada'), (2, 'bo');
INSERT INTO todo VALUES (1, 1, 'ada first', false), (2, 2, 'bo first', false), (3, 1, 'ada second', true);
CREATE TABLE note (id integer PRIMARY KEY, todo_id integer, body text NOT NULL);
INSERT INTO note VALUES (1, 1, 'on ada'), (2, 2, 'on bo'), (3, NULL, 'loose'), (4, NULL, 'hidden'), (5, 3, 'ada again'),
  (6, 1, 'ada third');
CREATE TABLE shared (id integer PRIMARY KEY, body text NOT NULL);
INSERT INTO shared VALUES (1, 'one');
CREATE TABLE slot (room integer, hour integer, label text NOT NULL, PRIMARY KEY (room, hour));
CREATE TABLE booking (id integer PRIMARY KEY, room integer NOT NULL, hour integer NOT NULL,
  FOREIGN KEY (room, hour) REFERENCES slot);
INSERT INTO slot VALUES (1, 9, 'a'), (1, 10, 'b'), (2, 9, 'c'), (2, 10, 'd');
INSERT INTO booking VALUES (1, 1, 9), (2, 2, 10), (3, 1, 10);
"""

OWN = {"user_id": {"_eq": "X-Hasura-User-Id"}}


def permission(role, body):
    return {"role": role, "permission": body}


# v2 REST endpoints: path, query-string and body variables, reads and writes.
QUERIES = [
    {"name": "one", "query": "query one($id: Int!) { todo_by_pk(id: $id) { id title done } }"},
    {"name": "list", "query": "query list($limit: Int, $done: Boolean) "
     "{ todo(order_by: {id: asc}, limit: $limit, where: {done: {_eq: $done}}) { id title } }"},
    {"name": "add", "query": "mutation add($id: Int!, $title: String!) "
     "{ insert_todo_one(object: {id: $id, title: $title}) { id user_id } }"},
    {"name": "finish", "query": "mutation finish($id: Int!) "
     "{ update_todo_by_pk(pk_columns: {id: $id}, _set: {done: true}) { id done } }"},
    {"name": "unfinished", "query": "mutation unfinished($id: Int!) "
     "{ update_todo_by_pk(pk_columns: {id: $id}, _set: {done: false}) { id done } }"},
    {"name": "unused", "query": "query unused { account { id } }"},
]


def rest(name, url, *methods):
    return {"name": name, "url": url, "methods": list(methods), "comment": "",
            "definition": {"query": {"collection_name": "app", "query_name": name}}}


ENDPOINTS = [rest("one", "todo/:id", "GET"), rest("list", "todos", "GET", "POST"),
             rest("add", "todo", "POST"), rest("finish", "todo/:id/done", "PUT", "PATCH"),
             rest("unfinished", "todo/:id/undone", "POST")]

# (method, path below /api/rest/, body). NEW is an id each user may create.
CALLS = [
    ("GET", "todo/1", None),
    ("GET", "todo/2", None),
    ("GET", "todos", None),
    ("GET", "todos?limit=1", None),
    ("POST", "todos", {"done": False}),
    ("GET", "todo/one", None),
    ("POST", "todo", {"id": "NEW", "title": "rest"}),
    ("POST", "todo", {"id": "NEW"}),
    ("PUT", "todo/1/done", None),
    ("PATCH", "todo/2/done", None),
    ("GET", "todo/1", None),
    ("POST", "todo/1/undone", None),
    ("POST", "todo/999/undone", None),
    ("GET", "todo/999", None),
    ("PUT", "todo/999/done", None),
    ("GET", "missing", None),
]


def send(base, method, target, body, headers):
    """The status and the JSON answer, or None where there is none."""
    data = None if body is None else json.dumps(body).encode()
    # A converted client calls every POST JSON, body or not.
    declared = data or method == "POST"
    request = urllib.request.Request(base + target, data=data, method=method,
                                     headers=dict(headers, **({"content-type": "application/json"} if declared else {})))
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            text = response.read()
            return response.status, json.loads(text) if text else None
    except urllib.error.HTTPError as error:
        text = error.read()
        try:
            return error.code, json.loads(text) if text else None
        except ValueError:
            return error.code, None


def migrated(routes, method, path, body):
    """The same call, patched as the import report says."""
    target, _, query = ("/api/rest/" + path).partition("?")
    for route in routes:
        old_method, template = route["from"].split(" ", 1)
        pattern = re.sub(r":(\w+)", r"(?P<\1>[^/]+)", template)
        found = re.fullmatch(pattern, target)
        if old_method != method or not found:
            continue
        new_method, new_template = route["to"].split(" ", 1)
        new_target = re.sub(r"\{(\w+)\}", lambda name: found.group(name.group(1)), new_template)
        if new_method == "GET" and body is not None:
            query, body = urllib.parse.urlencode({k: json.dumps(v) if isinstance(v, bool) else v
                                                  for k, v in body.items()}), None
        return new_method, new_target + ("?" + query if query else ""), body, route["unwrap"]
    return None


def compare_call(hasura_url, zig_url, routes, method, path, body, headers, captured):
    """v2 wraps the value under the root field and answers a missing row with
    null; the resource route answers the value itself or 404."""
    status, old = send(hasura_url, method, "/api/rest/" + path, body, headers)
    captured.append({"method": method, "path": path, "body": body, "status": status, "response": old})
    patched = migrated(routes, method, path, body)
    if patched is None:
        return "refused" if status >= 400 else ("unmapped", old), "refused"
    new_method, target, new_body, unwrap = patched
    new_status, new = send(zig_url, new_method, target, new_body, headers)
    before = "refused" if status >= 400 or old[unwrap] is None else old[unwrap]
    return before, "refused" if new_status >= 400 else new


SOURCE = {"version": 3, "query_collections": [{"name": "app", "definition": {"queries": QUERIES}}],
          "rest_endpoints": ENDPOINTS, "sources": [{
    "name": "default", "kind": "postgres",
    "configuration": {"connection_info": {"database_url": {"from_env": "HASURA_GRAPHQL_DATABASE_URL"}}},
    "tables": [
        {"table": {"schema": "public", "name": "account"},
         "array_relationships": [{"name": "todos", "using": {"foreign_key_constraint_on": {
             "table": {"schema": "public", "name": "todo"}, "column": "user_id"}}}],
         "select_permissions": [permission("user", {"columns": ["id", "name"],
                                                    "filter": {"id": {"_eq": "X-Hasura-User-Id"}}})]},
        {"table": {"schema": "public", "name": "todo"},
         "object_relationships": [{"name": "owner", "using": {"foreign_key_constraint_on": "user_id"}}],
         "remote_relationships": [{"name": "joined_notes", "definition": {"to_source": {
             "source": "default", "table": {"schema": "public", "name": "note"},
             "relationship_type": "array", "field_mapping": {"id": "todo_id"}}}}],
         "select_permissions": [permission("user", {"columns": ["id", "user_id", "title", "done"], "filter": OWN,
                                                    "allow_aggregations": True})],
         "insert_permissions": [permission("user", {"columns": ["id", "title"], "check": {},
                                                    "set": {"user_id": "x-hasura-user-id"}})],
         "update_permissions": [permission("user", {"columns": ["title", "done"], "filter": OWN, "check": None})],
         "delete_permissions": [permission("user", {"filter": OWN})]},
        {"table": {"schema": "public", "name": "note"},
         "object_relationships": [{"name": "todo", "using": {"manual_configuration": {
             "remote_table": {"schema": "public", "name": "todo"}, "column_mapping": {"todo_id": "id"}}}}],
         # v2's join between sources, into this one.
         "remote_relationships": [
             {"name": "joined", "definition": {"to_source": {
                 "source": "default", "table": {"schema": "public", "name": "todo"},
                 "relationship_type": "object", "field_mapping": {"todo_id": "id"}}}}],
         # A filter through a relationship, with every boolean operator.
         "select_permissions": [permission("user", {"columns": ["id", "todo_id", "body"], "limit": 2,
                                                    "filter": {"_or": [
             {"todo": {"user_id": {"_eq": "X-Hasura-User-Id"}}},
             {"_and": [{"todo_id": {"_is_null": True}}, {"_not": {"body": {"_in": ["hidden", "secret"]}}}]}]}})]},
        # Writes under a filter that admits every row, with checks of their own.
        {"table": {"schema": "public", "name": "shared"},
         "select_permissions": [permission("user", {"columns": ["id", "body"], "filter": {}})],
         "insert_permissions": [permission("user", {"columns": ["id", "body"], "check": {"body": {"_neq": ""}}})],
         "update_permissions": [permission("user", {"columns": ["body"], "filter": {},
                                                    "check": {"body": {"_neq": "forbidden"}}})],
         "delete_permissions": [permission("user", {"filter": {}})]},
        # A two-column foreign key, followed both ways.
        {"table": {"schema": "public", "name": "slot"},
         "array_relationships": [{"name": "bookings", "using": {"foreign_key_constraint_on": {
             "table": {"schema": "public", "name": "booking"}, "columns": ["room", "hour"]}}}],
         "select_permissions": [permission("user", {"columns": ["room", "hour", "label"], "filter": {}})]},
        {"table": {"schema": "public", "name": "booking"},
         "object_relationships": [{"name": "slot", "using": {"foreign_key_constraint_on": ["room", "hour"]}}],
         "select_permissions": [permission("user", {"columns": ["id", "room", "hour"],
                                                    "filter": {"slot": {"label": {"_neq": "d"}}}})]},
    ]}]}

CASES = [
    "{ todo(order_by: {id: asc}) { id user_id title done } }",
    "{ account { name todos(order_by: {id: asc}) { id title } } }",
    "{ todo(order_by: {id: asc}) { id owner { name } } }",
    "{ todo_by_pk(id: 2) { title } }",
    "{ todo_aggregate { aggregate { count } } }",
    "mutation { insert_todo_one(object: {id: ID, title: \"added\"}) { id user_id done } }",
    "mutation { insert_todo_one(object: {id: 99, title: \"forged\", user_id: 2}) { id } }",
    "mutation { update_todo(where: {id: {_in: [1, 2]}}, _set: {done: true}) { affected_rows } }",
    "mutation { update_todo(where: {id: {_eq: 1}}, _set: {user_id: 2}) { affected_rows } }",
    "mutation { delete_todo(where: {id: {_in: [2, 3]}}) { affected_rows returning { id } } }",
    "{ todo(order_by: {id: asc}) { id title done } }",
    "{ note(order_by: {id: asc}) { id body } }",
    "{ todo_aggregate(where: {done: {_eq: false}}) { aggregate { count max { id } } nodes { id } } }",
    "{ note(order_by: {id: desc}, limit: 5) { id todo { title } } }",
    "{ note(order_by: {id: asc}) { id joined { id title } } }",
    "{ todo(order_by: {id: asc}) { id joined_notes(order_by: {id: desc}, limit: 2) { id } } }",
    "mutation { insert_shared_one(object: {id: ID, body: \"new\"}) { id body } }",
    "mutation { update_shared(where: {}, _set: {body: \"all\"}) { affected_rows } }",
    "{ shared(order_by: {id: asc}) { id body } }",
    "{ booking(order_by: {id: asc}) { id slot { label } } }",
    "{ slot(order_by: [{room: asc}, {hour: asc}]) { label bookings(order_by: {id: asc}) { id } } }",
    "mutation { delete_shared(where: {id: {_eq: 1}}) { affected_rows } }",
    "mutation { insert_shared_one(object: {id: 90, body: \"\"}) { id } }",
    "mutation { update_shared(where: {}, _set: {body: \"forbidden\"}) { affected_rows } }",
    "{ shared(order_by: {id: asc}) { id body } }",
]


# A value left out of a filter must not widen what is read or written.
FILTER = "query($d: Boolean) { todo(where: {done: {_eq: $d}}, order_by: {id: asc}) { id } }"
VARIABLES = [
    (FILTER, {"d": True}),
    (FILTER, {"d": None}),
    (FILTER, {}),
    ("{ todo(where: {done: {_eq: null}}) { id } }", {}),
    ("query($d: Boolean) { todo(where: {done: {_is_null: $d}}) { id } }", {}),
    ("query($c: Boolean_comparison_exp) { todo(where: {done: $c}) { id } }", {}),
    ("query($w: todo_bool_exp) { todo(where: $w, order_by: {id: asc}) { id } }", {}),
    ("query($n: Int) { todo(limit: $n, order_by: {id: asc}) { id } }", {}),
    ("mutation($d: Boolean) { delete_todo(where: {done: {_eq: $d}}) { affected_rows } }", {}),
    ("mutation($d: Boolean) { delete_todo(where: {_or: [{done: {_eq: $d}}]}) { affected_rows } }", {"d": None}),
]


def outcome(response):
    """Both refuse, or both answer the same data."""
    body = response["body"]
    if not isinstance(body, dict) or "errors" in body:
        return "refused"
    return body["data"]


def split(directory, metadata):
    """The export as the CLI's directory of files; JSON is YAML flow syntax."""
    source = dict(metadata["sources"][0])
    tables = source.pop("tables")
    source["tables"] = "!include default/tables/tables.yaml"
    folder = directory / "databases/default/tables"
    folder.mkdir(parents=True)
    (directory / "version.yaml").write_text("version: 3\n")
    (directory / "actions.graphql").write_text("")
    (directory / "cron_triggers.yaml").write_text("[]\n")
    for key in ("query_collections", "rest_endpoints"):
        (directory / (key + ".yaml")).write_text(json.dumps(metadata[key]) + "\n")
    (directory / "databases/databases.yaml").write_text(json.dumps([source]) + "\n")
    names = []
    for table in tables:
        name = "{schema}_{name}.yaml".format(**table["table"])
        (folder / name).write_text("".join(f"{key}: {json.dumps(value)}\n" for key, value in table.items()))
        names.append(f'- "!include {name}"\n')
    (folder / "tables.yaml").write_text("".join(names))


def main():
    key = secrets.token_hex(32)
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        net = "pg-gql-import-" + uuid.uuid4().hex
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
            return subprocess.run(
                ["docker", "exec", "-i", db, "psql", "-q", "-t", "-A", "-v", "ON_ERROR_STOP=1",
                 "-U", "pggql", "-d", database],
                input=sql, text=True, check=True, capture_output=True, timeout=60).stdout.strip()

        for database in ("hge", "zig"):
            psql("pggql", f"CREATE DATABASE {database}")
            psql(database, SEED)
        bind("zig", "127.0.0.1", port(db, 5432), "pggql", key)

        env = dict(FLAGS, HASURA_GRAPHQL_ADMIN_SECRET=key,
                   HASURA_GRAPHQL_DATABASE_URL=f"postgres://pggql:{key}@fixture:5432/hge")
        hge = start("-p", "127.0.0.1::8080",
                    *[item for k, v in env.items() for item in ("-e", f"{k}={v}")], HASURA)
        hasura_url = "http://127.0.0.1:" + port(hge, 8080)
        wait(lambda: http_ok(hasura_url + "/healthz"), "Hasura startup")

        def admin(kind, args, **extra):
            response = post(hasura_url + "/v1/metadata", {"type": kind, "args": args, **extra},
                            {"x-hasura-admin-secret": key})
            if response["status"] != 200:
                raise RuntimeError(f"Hasura {kind} failed: {response}")
            return response["body"]

        admin("replace_metadata", {"allow_inconsistent_metadata": False, "metadata": SOURCE})
        exported = Path(directory) / "export.json"
        exported.write_text(json.dumps(admin("export_metadata", {}, version=2)))

        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        base = dict(clean, PG_GQL_DB_PORT=port(db, 5432), PG_GQL_DB_PASSWORD=key, PG_GQL_DB_NAME="zig",
                    PG_GQL_ADMIN_SECRET=key, PG_GQL_LISTEN_HOST="127.0.0.1")
        snapshot, native = Path(directory) / "catalog.json", Path(directory) / "metadata.json"
        server = str(ROOT / "zig-out/bin/pg-gql-server")
        subprocess.run([server], env=dict(base, PG_GQL_EXPORT_SCHEMA_FILE=str(snapshot)), check=True,
                       stderr=subprocess.DEVNULL, timeout=60)
        cli = str(ROOT / "zig-out/bin/pg-gql")

        def convert(source, output):
            return subprocess.run([cli, "import", str(source), str(snapshot), str(output)],
                                  capture_output=True, text=True, timeout=60)

        def bundle(metadata, catalog):
            done = subprocess.run([cli, "bundle", str(metadata), str(catalog)],
                                  capture_output=True, text=True, check=True, timeout=60)
            return json.loads(done.stdout)

        def serve(name, environment, log_path):
            """Start pg-gql and return its URL and the bundle it says it serves."""
            chosen, log = free_port(), open(log_path, "w")
            scope.callback(log.close)
            process = subprocess.Popen([server], env=dict(environment, PG_GQL_LISTEN_PORT=chosen),
                                       stdout=subprocess.DEVNULL, stderr=log)
            scope.callback(process.wait, timeout=10)
            scope.callback(process.terminate)
            url = "http://127.0.0.1:" + chosen
            wait(lambda: process.poll() is None and http_ok(url + "/readyz"), name + " startup")
            digest = re.search(r"bundle ([0-9a-f]{64})", Path(log_path).read_text())
            assert digest, Path(log_path).read_text()
            return url, digest.group(1)

        imported = convert(exported, native)
        if imported.returncode != 0:
            sys.exit(f"import failed ({imported.returncode}):\n{imported.stdout}{imported.stderr}")

        # Names unchanged: the project stands alone with every document as it
        # was, and building it needs no importer (G2.13).
        documents = Path(directory) / "documents"
        documents.mkdir()
        written = {}
        for index, case in enumerate(CASES):
            written[f"case{index:02}.graphql"] = case.replace("ID", "11")
        for name, text in written.items():
            (documents / name).write_text(text)
        standalone = Path(directory) / "standalone"
        command = [cli, "convert", str(exported), str(snapshot), str(standalone), "--project", "shared-notes",
                   "--clients", str(documents), "--isolation"]
        done = subprocess.run([*command, "schema"], capture_output=True, text=True, timeout=60)
        assert done.returncode == 2 and "IsolationNeedsMatchingNames" in done.stdout and not standalone.exists(), done.stdout
        done = subprocess.run([*command, "shared"], capture_output=True, text=True, timeout=60)
        assert done.returncode == 0, done.stdout
        assert json.loads((standalone / "project/tenancy.json").read_text())["shared"]["column"] == "tenant_id"
        shutil.rmtree(standalone)
        done = subprocess.run([*command, "database"], capture_output=True, text=True, timeout=60)
        assert done.returncode == 0, done.stdout[-3000:]
        report = json.loads(done.stdout)
        assert {p.name: p.read_text() for p in (standalone / "clients").iterdir()} == written
        assert report["semantic_hash"] == bundle(standalone / "project/metadata.json", snapshot)["bundle"]
        # A project declaring the same in any order has the same identity.
        reordered = json.loads((standalone / "project/metadata.json").read_text())
        assert len(reordered["tables"]) > 1 and len(reordered["roles"][0]["select"]) > 1
        for section in ("tables", "relationships", "roles", "endpoints"):
            reordered[section].reverse()
        for role in reordered["roles"]:
            role["select"].reverse()
            for grant in role["select"]:
                grant["columns"].reverse()
                grant["relationships"].reverse()
        fresh = Path(directory) / "fresh-project.json"
        fresh.write_text(json.dumps(reordered))
        assert bundle(fresh, snapshot)["bundle"] == report["semantic_hash"], "declaration order changes the bundle"
        again = subprocess.run([*command, "database"], capture_output=True, text=True, timeout=60)
        assert again.returncode == 2 and "DirectoryNotEmpty" in again.stdout, again.stdout

        # The same export converts to the same bytes every time.
        second = Path(directory) / "standalone-again"
        repeat = subprocess.run([*command[:4], str(second), *command[5:], "database"],
                                capture_output=True, text=True, timeout=60)
        assert repeat.returncode == 0 and repeat.stdout == done.stdout, repeat.stdout[-3000:]
        emitted = lambda root: {p.relative_to(root): p.read_bytes() for p in root.rglob("*") if p.is_file()}
        assert emitted(second) == emitted(standalone)

        # The split YAML directory converts to the same project.
        tree, again = Path(directory) / "tree", Path(directory) / "again.json"
        split(tree, json.loads(exported.read_text())["metadata"])
        from_tree = convert(tree, again)
        assert from_tree.returncode == 0, from_tree.stdout + from_tree.stderr
        assert again.read_text() == native.read_text(), "directory and JSON imports differ"

        # A link out of the bundle is not followed.
        (tree / "network.yaml").symlink_to(exported)
        linked = convert(tree, Path(directory) / "linked.json")
        assert linked.returncode == 1 and not (Path(directory) / "linked.json").exists(), linked.stdout

        # A blocked project writes nothing.
        broken = json.loads(exported.read_text())
        broken["metadata"]["cron_triggers"] = [{"name": "nightly", "webhook": "http://x", "schedule": "* * * * *"}]
        refused_input, refused_output = Path(directory) / "broken.json", Path(directory) / "refused.json"
        refused_input.write_text(json.dumps(broken))
        refused = convert(refused_input, refused_output)
        assert refused.returncode == 2 and not refused_output.exists(), refused

        # The two-source tenant corpus is outside what one server serves.
        tenants = convert(ROOT / "test/corpus/tenants/v2-metadata.json", refused_output)
        assert tenants.returncode == 2 and not refused_output.exists(), tenants
        blocked = {e["path"] for e in json.loads(tenants.stdout)["entries"] if e["class"] == "blocked"}
        assert "sources[1]" in blocked, sorted(blocked)

        served = dict(base, PG_GQL_METADATA_FILE=str(native))
        zig_url, digest = serve("pg-gql", served, Path(directory) / "server.log")

        # Another database with the same migrations has other OIDs, and the
        # operator may have rotated secrets. The bundle is the same.
        psql("pggql", "CREATE DATABASE other")
        psql("other", "CREATE TYPE filler AS (a integer); CREATE TABLE unrelated (id serial); DROP TABLE unrelated;")
        psql("other", SEED)
        bind("other", "127.0.0.1", port(db, 5432), "pggql", key)
        rotated = dict(served, PG_GQL_DB_NAME="other", PG_GQL_ADMIN_SECRET=secrets.token_hex(32))
        _, again_digest = serve("second pg-gql", rotated, Path(directory) / "other.log")
        manifest = bundle(native, snapshot)
        assert digest == again_digest == manifest["bundle"], (digest, again_digest, manifest["bundle"])
        assert [role["name"] for role in manifest["roles"]] == ["user"], manifest

        differences, run, refusals = [], 0, []
        for user in (1, 2):
            for case in CASES:
                query = case.replace("ID", str(10 + user))
                headers = {"x-hasura-admin-secret": key, "x-hasura-role": "user", "x-hasura-user-id": str(user)}
                answers = [outcome(post(url + "/v1/graphql", {"query": query}, headers))
                           for url in (hasura_url, zig_url)]
                run += 1
                if answers[0] == "refused":
                    refusals.append((user, CASES.index(case)))
                if answers[0] != answers[1]:
                    differences.append((user, query, answers))
        for user in (1, 2):
            headers = {"x-hasura-admin-secret": key, "x-hasura-role": "user", "x-hasura-user-id": str(user)}
            for query, variables in VARIABLES:
                answers = [outcome(post(url + "/v1/graphql", {"query": query, "variables": variables}, headers))
                           for url in (hasura_url, zig_url)]
                run += 1
                if answers[0] != answers[1]:
                    differences.append((user, f"{query} {variables}", answers))
        routes = json.loads(imported.stdout)["routes"]
        assert [(r["from"], r["to"]) for r in routes if r["from"].endswith("/todos")] == [
            ("GET /api/rest/todos", "GET /api/v1/todos"), ("POST /api/rest/todos", "GET /api/v1/todos")], routes
        # Nothing answers where v2 did.
        operator = {"x-hasura-admin-secret": key}
        for method, path in (("GET", "todo/1"), ("GET", "todos"), ("PUT", "todo/1/done")):
            assert send(zig_url, method, "/api/rest/" + path, None, operator)[0] == 404, (method, path)
        # A route answers its methods and says which; a path without its value is no route.
        for method, target, status in (("DELETE", "/api/v1/todo/1", 405), ("GET", "/api/v1/todo/1/done", 405),
                                       ("GET", "/api/v1/todo/", 404), ("PUT", "/api/v1/todo/%ff/done", 400),
                                       ("PUT", "/api/v1/todo/one/done", 400)):
            assert send(zig_url, method, target, None, operator)[0] == status, (method, target)
        management = free_port()
        serve("management pg-gql", dict(served, PG_GQL_MANAGEMENT_PORT=management), Path(directory) / "management.log")
        # A form on another page cannot write: a POST must call itself JSON.
        for content_type in (None, "text/plain", "application/x-www-form-urlencoded"):
            bare = urllib.request.Request(zig_url + "/api/v1/todo/1/undone", method="POST", headers=operator)
            if content_type:
                bare.add_header("content-type", content_type)
            else:
                bare.add_unredirected_header("content-type", "")
            try:
                urllib.request.urlopen(bare, timeout=30)
                raise AssertionError(content_type)
            except urllib.error.HTTPError as error:
                assert error.code == 415, (content_type, error.code)
        # A body of unknown length is refused, never silently dropped.
        chunked = urllib.request.Request(zig_url + "/api/v1/todo", method="POST", data=iter([b'{"id": 77}']),
                                         headers=dict(operator, **{"content-type": "application/json"}))
        try:
            urllib.request.urlopen(chunked, timeout=30)
            raise AssertionError("chunked body accepted")
        except urllib.error.HTTPError as error:
            assert error.code == 411, error.code
        documented = send("http://127.0.0.1:" + management, "GET", "/openapi?role=user", None, operator)[1]["paths"]
        body_schema = documented["/api/v1/todo"]["post"]["requestBody"]["content"]["application/json"]["schema"]
        assert sorted(body_schema["required"]) == ["id", "title"], body_schema
        assert [p["name"] for p in documented["/api/v1/todos"]["get"]["parameters"]] == ["limit", "done"]
        described = send("http://127.0.0.1:" + management, "GET", "/openapi", None, operator)[1]["paths"]
        assert set(described["/api/v1/todo/{id}/done"]) == {"put", "patch"}, described.keys()
        assert not [path for path in described if path.startswith("/api/rest")], described.keys()
        calls, captured = 0, []
        for user in (1, 2):
            headers = {"x-hasura-admin-secret": key, "x-hasura-role": "user", "x-hasura-user-id": str(user)}
            for method, path, body in CALLS:
                if body and body.get("id") == "NEW":
                    body = dict(body, id=20 + user)
                answers = list(compare_call(hasura_url, zig_url, routes, method, path, body, headers, captured))
                captured[-1]["user"] = user
                calls += 1
                if answers[0] != answers[1]:
                    differences.append((user, f"{method} {path} {body}", answers))
        rows = [f"SELECT json_agg(t ORDER BY id) FROM {name} t" for name in ("account", "todo", "note", "shared", "booking")]
        for query in rows:
            if psql("hge", query) != psql("zig", query):
                differences.append(("rows", query, [psql("hge", query), psql("zig", query)]))
        # What v2 answered, successes and failures, kept for clients to be checked
        # against after v2 is gone. A change here is a change in the pinned v2.
        fixtures = Path(__file__).with_name("rest_v2.json")
        said = json.dumps(captured, indent=1, sort_keys=True) + "\n"
        if "--update" in sys.argv[1:]:
            fixtures.write_text(said)
        elif fixtures.read_text() != said:
            differences.append(("v2 REST", "answers differ from " + fixtures.name,
                                [c for c in captured if c not in json.loads(fixtures.read_text())][:3]))
        for difference in differences:
            print("DIFFERENT", difference)
        if differences:
            sys.exit(f"import e2e failed: {len(differences)} differences in {run} requests")
        # Agreement means little if both refuse everything: only the forged owner is refused.
        # Refused: the forged owner, and writes a check rejects.
        if refusals != [(user, case) for user in (1, 2) for case in (6, 8, 22, 23)]:
            sys.exit(f"import e2e failed: unexpected refusals {refusals}")
        print(f"import e2e passed: {run} GraphQL and {calls} REST requests and final rows agree")


if __name__ == "__main__":
    main()
