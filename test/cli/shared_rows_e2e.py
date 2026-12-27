"""Tenants that share tables. One server holds them all; each must see exactly
what it would see in a database of its own, whatever it asks and whatever the
others do. The same requests go to the shared server and, for each tenant, to a
server over a database with that tenant's rows alone: answers and rows must be
equal. Then what should be refused is tried.

    zig build && python3 test/cli/shared_rows_e2e.py
"""
import base64
from concurrent.futures import ThreadPoolExecutor
import contextlib
import copy
import hashlib
import hmac
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test/replay", "test/http", "test/cli", "test/operations"):
    sys.path.insert(0, str(ROOT / directory))
from shared_cache_e2e import REDIS  # noqa: E402
from replay import POSTGRES, docker, free_port, http_ok, port, post, wait  # noqa: E402
from subscriptions_e2e import client  # noqa: E402
from tenant_isolation_e2e import global_id  # noqa: E402

BIN = ROOT / "zig-out/bin"
TENANTS = ("north", "south", "west")

# `note` refers to a task without its tenant, and tenants use the same task
# numbers: anything not held to the tenant would show another's notes.
DDL = """
CREATE EXTENSION pg_trgm;
CREATE TABLE org (id text PRIMARY KEY, name text NOT NULL);
CREATE TABLE membership (subject text, tenant_id text REFERENCES org, role text NOT NULL, PRIMARY KEY (subject, tenant_id));
CREATE TABLE country (code text PRIMARY KEY, name text NOT NULL);
CREATE TABLE flag (tenant_id text NOT NULL, name text NOT NULL, PRIMARY KEY (tenant_id, name));
CREATE TABLE project (tenant_id text NOT NULL REFERENCES org, id int, name text NOT NULL, owner text, PRIMARY KEY (tenant_id, id));
CREATE TABLE task (tenant_id text NOT NULL, id int, project_id int NOT NULL, title text NOT NULL, done boolean NOT NULL DEFAULT false,
  points int NOT NULL DEFAULT 1, PRIMARY KEY (tenant_id, id),
  FOREIGN KEY (tenant_id, project_id) REFERENCES project ON DELETE CASCADE, CONSTRAINT task_title UNIQUE (tenant_id, title));
CREATE TABLE note (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, tenant_id text NOT NULL, task_id int NOT NULL, body text NOT NULL);
CREATE TABLE handle (name text PRIMARY KEY, tenant_id text NOT NULL, uses int NOT NULL DEFAULT 0);
CREATE FUNCTION find_task(part text) RETURNS SETOF task LANGUAGE sql STABLE AS $$ SELECT * FROM task WHERE title LIKE '%' || part || '%' $$;
CREATE FUNCTION task_remarks(t task) RETURNS SETOF note LANGUAGE sql STABLE AS $$ SELECT * FROM note WHERE task_id = t.id $$;
CREATE FUNCTION finish(session json, task_id int) RETURNS SETOF task LANGUAGE sql VOLATILE AS
  $$ UPDATE task SET done = true WHERE id = task_id AND tenant_id = session->>'x-hasura-tenant-id' RETURNING * $$;
"""


def seed(tenant):
    n = TENANTS.index(tenant)
    # A flag, a finished task and the counts differ, so a rule that looks into
    # another tenant's rows gives another answer.
    out = f"""INSERT INTO org VALUES ('{tenant}', 'The {tenant}');
INSERT INTO membership VALUES ('{tenant}-user', '{tenant}', 'member'), ('{tenant}-boss', '{tenant}', 'manager');
INSERT INTO project VALUES ('{tenant}', 1, '{tenant} home', '{tenant}-user'), ('{tenant}', 2, '{tenant} work', NULL);
INSERT INTO handle VALUES ('{tenant}-handle', '{tenant}', 1);
"""
    if tenant == "south":
        out += "INSERT INTO flag VALUES ('south', 'open');\n"
    for i in range(1, 4 + n):
        out += f"INSERT INTO task VALUES ('{tenant}', {i}, {1 + i % 2}, '{tenant} task {i}', {str(i % (2 + n) == 0).lower()}, {i * (n + 1)});\n"
        for j in range(i % 3 + n):
            out += f"INSERT INTO note (tenant_id, task_id, body) VALUES ('{tenant}', {i}, '{tenant} note {i}.{j}');\n"
    return out


GLOBAL = "INSERT INTO country VALUES ('NO', 'Norway'), ('SE', 'Sweden');"
CLAIM = "x-hasura-tenant-id"
PRESET = {"insert_session_presets": {"tenant_id": CLAIM}}


def relation(source, name, target, kind, *columns):
    return {"source": source, "name": name, "target": target, "kind": kind, "columns": [{"source": a, "target": b} for a, b in columns]}


# The rules never mention the tenant, but as the preset a database of its own
# needs: there, nothing is known of tenants.
METADATA = {
    "version": 1,
    "tables": ["org", "membership", "country", "flag", "project", "task", "note", "handle"],
    "extensions": [{"name": "pg_trgm", "only": ["task.title", "note.body"]}],
    "column_names": {"handle": {"tenant_id": "account"}},
    "pages": ["task"], "entities": ["task"], "global_ids": [{"table": "task", "type": "task"}],
    "relationships": [
        relation("project", "tasks", "task", "array", ("tenant_id", "tenant_id"), ("id", "project_id")),
        relation("task", "project", "project", "object", ("tenant_id", "tenant_id"), ("project_id", "id")),
        relation("task", "notes", "note", "array", ("id", "task_id")),
        relation("note", "task", "task", "object", ("task_id", "id"))],
    "functions": [{"name": "find_task"}, {"name": "finish", "exposed_as": "mutation", "session_argument": "session"}],
    "computed_fields": [{"source": "task", "name": "remarks", "function": "task_remarks"}],
    "endpoints": [{"name": "tasks", "method": "GET", "path": "/api/v1/tasks", "query": "query { task(order_by: {id: asc}) { id title } }"}],
    "limits": {"roles": {"manager": {"requests_per_minute": 5}}},
    "roles": [
        {"name": "member", "functions": ["finish"], "select": [
            {"collection": "org", "columns": ["id", "name"], "predicate": {}, "update_columns": ["name"]},
            {"collection": "country", "columns": ["code", "name"], "predicate": {}},
            {"collection": "project", "columns": ["tenant_id", "id", "name", "owner"], "predicate": {}, "allow_aggregates": True, "relationships": ["tasks"],
             "insert_columns": ["id", "name", "owner"], "update_columns": ["name", "owner"], "allow_delete": True, **PRESET},
            {"collection": "task", "columns": ["tenant_id", "id", "project_id", "title", "done", "points"], "predicate": {}, "allow_aggregates": True,
             "relationships": ["project", "notes"], "insert_columns": ["id", "project_id", "title", "done", "points"],
             "update_columns": ["title", "done", "points"], "allow_delete": True, **PRESET},
            {"collection": "note", "columns": ["task_id", "body"], "predicate": {}, "allow_aggregates": True, "relationships": ["task"],
             "insert_columns": ["task_id", "body"], "update_columns": ["body"], "allow_delete": True, **PRESET},
            {"collection": "handle", "columns": ["name", "uses"], "predicate": {}, "insert_columns": ["name", "uses"], "update_columns": ["uses"],
             "insert_session_presets": {"account": CLAIM}}]},
        # Rules that look into other tables, and writes with scopes of their own.
        {"name": "flagged", "select": [
            {"collection": "task", "columns": ["id", "title"], "allow_aggregates": True,
             "predicate": {"_exists": {"_table": "flag", "_where": {"name": {"_eq": "open"}}}},
             "insert_columns": ["id", "project_id", "title"], "insert_scope": {"_exists": {"_table": "flag", "_where": {}}},
             "update_columns": ["title"], "update_filter": {"_exists": {"_table": "flag", "_where": {}}},
             "allow_delete": True, "delete_filter": {"_exists": {"_table": "flag", "_where": {}}}, **PRESET},
            {"collection": "note", "columns": ["task_id", "body"], "predicate": {"task": {"done": {"_eq": True}}}}]},
        {"name": "loose", "select": [
            {"collection": "task", "columns": ["id", "title"], "predicate": {"_not": {"notes": {}}},
             "insert_columns": ["id", "project_id", "title"], "insert_scope": {},
             "update_columns": ["title", "done"], "update_filter": {}, "allow_delete": True, "delete_filter": {}, **PRESET}]},
        # A role made of two, whose reads are masked cell by cell.
        {"name": "titles", "select": [{"collection": "task", "columns": ["id", "title"], "predicate": {"done": {"_eq": False}}}]},
        {"name": "scores", "select": [{"collection": "task", "columns": ["id", "points"], "predicate": {"notes": {}}}]},
        {"name": "manager", "select": [{"collection": "project", "columns": ["id", "name"], "predicate": {}}]},
    ],
    "inherited_roles": [{"name": "both", "roles": ["titles", "scores"]}],
}
ROLES = [role["name"] for role in METADATA["roles"]] + ["both"]

READS = [
    ("member", "{ org { id name } country(order_by: {code: asc}) { code } }"),
    ("member", "{ project(order_by: {id: asc}) { id name tasks(order_by: {id: asc}) { id title project { name } notes(order_by: {body: asc}) { body task { title } } } } }"),
    ("member", "{ task(order_by: {id: asc}) { id notes_aggregate { aggregate { count max { body } } } remarks(order_by: {body: asc}) { body } } }"),
    ("member", "{ task(order_by: [{notes_aggregate: {count: desc}}, {id: asc}]) { id } }"),
    ("member", "{ task(order_by: [{notes_aggregate: {max: {body: desc}}}, {id: asc}]) { id } note(order_by: [{task: {title: desc}}, {body: asc}]) { body } }"),
    ("member", '{ task(where: {notes: {body: {_like: "%note%"}}}, order_by: {id: asc}) { id } a: task(where: {_not: {notes: {}}}, order_by: {id: asc}) { id } }'),
    ("member", "{ task(where: {notes_aggregate: {count: {predicate: {_gte: 2}}}}, order_by: {id: asc}) { id } }"),
    ("member", "{ task_aggregate(order_by: {id: asc}) { aggregate { count sum { points } avg { points } max { title } } nodes { id } } project_aggregate(where: {tasks: {}}) { aggregate { count } } }"),
    ("member", "{ note(distinct_on: task_id, order_by: [{task_id: asc}, {body: desc}]) { task_id body } }"),
    ("member", '{ find_task(args: {part: "task"}, order_by: {id: asc}) { id title notes_aggregate { aggregate { count } } } find_task_aggregate(args: {part: "1"}) { aggregate { count } } }'),
    ("member", "query @cached { task(order_by: {id: asc}) { title } }"),
    ("member", '{ handle(order_by: {name: asc}) { name uses } note(where: {task: {project: {name: {_like: "%home"}}}}, order_by: {body: asc}) { body } }'),
    ("member", '{ task(order_by: [{title_similarity: {to: "south task 2"}}, {id: asc}], limit: 3) { id title_similarity(to: "south task 2") } note(where: {body_similar: "note 1.0"}, order_by: {body: asc}) { body } }'),
    ("flagged", "{ task(order_by: {id: asc}) { id title } task_aggregate { aggregate { count } } note(order_by: {body: asc}) { body } }"),
    ("loose", "{ task(order_by: {id: asc}) { id title } }"),
    ("both", "{ task(order_by: {id: asc}) { id title points } }"),
    ("both", '{ task(where: {title: {_like: "%"}}, order_by: [{points: desc}, {id: asc}]) { id } }'),
]

WRITES = [
    ("member", 'mutation { insert_project_one(object: {id: 9, name: "new", tasks: {data: [{id: 90, title: "a"}, {id: 91, title: "b", points: 3}]}}) { id tasks(order_by: {id: asc}) { id title } } }'),
    ("member", 'mutation { insert_task_one(object: {id: 92, title: "c", project: {data: {id: 10, name: "above"}}}) { id project { name } } }'),
    ("member", 'mutation { insert_note(objects: [{task_id: 1, body: "x"}, {task_id: 2, body: "y"}]) { affected_rows returning { body task { title } } } }'),
    ("member", 'mutation { insert_task(objects: [{id: 1, project_id: 1, title: "again", points: 50}], on_conflict: {constraint: task_pkey, update_columns: [title, points]}) { affected_rows returning { id title points project { name } } } }'),
    ("member", 'mutation { insert_task(objects: [{id: 93, project_id: 1, title: "again"}], on_conflict: {constraint: task_title, update_columns: []}) { affected_rows } }'),
    ("member", 'mutation { insert_task_one(object: {id: 1, project_id: 1, title: "taken"}) { id } }'),
    ("member", 'mutation { update_task(where: {notes: {body: {_eq: "x"}}}, _set: {title: "noted"}, _inc: {points: 1}) { affected_rows returning { id points notes_aggregate { aggregate { count } } } } }'),
    ("member", 'mutation { update_task_many(updates: [{where: {id: {_eq: 2}}, _set: {title: "two"}}, {where: {}, _inc: {points: 1}}]) { affected_rows } }'),
    ("member", 'mutation { update_note(where: {}, _set: {body: "same"}) { affected_rows } update_org(where: {}, _set: {name: "renamed"}) { affected_rows } }'),
    ("member", "mutation { finish(args: {task_id: 1}) { id done } }"),
    ("flagged", 'mutation { update_task(where: {id: {_eq: 1}}, _set: {title: "flagged"}) { affected_rows } }'),
    ("flagged", 'mutation { insert_task_one(object: {id: 70, project_id: 1, title: "scoped"}) { id } }'),
    ("flagged", "mutation { delete_task(where: {id: {_eq: 70}}) { affected_rows } }"),
    ("loose", "mutation { update_task(where: {id: {_gt: 0}}, _set: {done: true}) { affected_rows } }"),
    ("loose", 'mutation { insert_task_one(object: {id: 71, project_id: 1, title: "loose"}) { id } }'),
    ("loose", "mutation { delete_task(where: {id: {_eq: 71}}) { affected_rows } }"),
    ("member", "mutation { delete_note(where: {task: {id: {_eq: 2}}}) { affected_rows returning { task_id } } }"),
    ("member", "mutation { delete_project(where: {id: {_eq: 2}}) { affected_rows returning { name } } }"),
]
WATCHED = ("org", "membership", "country", "flag", "project", "task", "handle")
CALLS = []


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        CALLS.append((self.headers.get("x-pggql-tenant"), body["session_variables"].get(CLAIM)))
        data = json.dumps({"seen": self.headers.get("x-pggql-tenant")}).encode()
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def main():
    password, key = secrets.token_hex(24), secrets.token_hex(32)
    handler = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=handler.serve_forever, daemon=True).start()
    metadata = dict(METADATA, action_types=[{"name": "Seen", "kind": "object", "fields": [{"name": "seen", "type": "String"}]}],
                    actions=[{"name": "whoami", "operation": "query", "output": "Seen!", "roles": ["member"],
                              "url": f"http://127.0.0.1:{handler.server_port}/"}])
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        scope.callback(handler.shutdown)
        directory = Path(temporary)
        db = docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + password, POSTGRES)
        scope.callback(docker, "rm", "-f", "-v", db)
        wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0, "PostgreSQL")
        database_port = int(port(db, 5432))

        def psql(sql, database):
            done = subprocess.run(["docker", "exec", "-i", db, "psql", "-qtA", "-v", "ON_ERROR_STOP=1", "-h", "127.0.0.1", "-U", "pggql", "-d", database],
                                  input=sql, capture_output=True, text=True, timeout=60)
            assert done.returncode == 0, (sql, done.stderr)
            return done.stdout.strip()

        def write(name, value):
            path = directory / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(value if isinstance(value, str) else json.dumps(value))
            return path

        write("migrations/0001_init.sql", DDL)
        base = {"PG_GQL_DB_PORT": str(database_port), "PG_GQL_DB_USER": "pggql", "PG_GQL_DB_PASSWORD": password, "PG_GQL_LISTEN_HOST": "127.0.0.1",
                "PG_GQL_ADMIN_SECRET": secrets.token_hex(32), "PG_GQL_CURSOR_KEYS": "k" * 40, "PG_GQL_POOL_SIZE": "2",
                "PG_GQL_SUBSCRIPTION_INTERVAL_MS": "200",
                "PG_GQL_JWT_PROVIDERS": json.dumps([{"issuer": i, "audience": "a", "hs256_key": key} for i in ("i", "signer")])}

        def cli(*args):
            done = subprocess.run([str(BIN / "pg-gql"), *map(str, args)], capture_output=True, text=True, timeout=60,
                                  env={"PATH": os.environ["PATH"], "PGPASSWORD": password})
            assert done.returncode == 0, (args, done.stdout, done.stderr)

        def prepare(database, manifest):
            psql(f"CREATE DATABASE {database}", "pggql")
            where = write(f"{database}-targets.json", {"db": {"host": "127.0.0.1", "port": database_port, "user": "pggql", "database": database}})
            declared = write(f"{database}.json", manifest)
            cli("setup", declared, where)
            cli("setup", declared, where)
            cli("migrate", declared, where, directory / "migrations")
            return declared

        def start(database, manifest, described, **extra):
            listen = free_port()
            log = directory / f"log-{listen}"
            with log.open("w") as sink:
                process = subprocess.Popen([str(BIN / "pg-gql-server")], stdout=sink, stderr=sink, env=dict(
                    base, PG_GQL_DB_NAME=database, PG_GQL_LISTEN_PORT=listen, PG_GQL_TENANCY_PATH=str(manifest),
                    PG_GQL_METADATA_FILE=str(write(f"metadata-{listen}.json", described)), **extra))
            scope.callback(process.wait, timeout=10)
            scope.callback(process.terminate)
            url = "http://127.0.0.1:" + listen
            wait(lambda: process.poll() is not None or http_ok(url + "/readyz"), database)
            return process, url, log

        def serve(database, manifest, described=metadata, **extra):
            process, url, log = start(database, manifest, described, **extra)
            assert process.poll() is None, log.read_text()
            return url

        def refused(error, manifest, described=metadata, **extra):
            process, _, log = start("pooled", manifest, described, **extra)
            assert process.poll() is not None and error in log.read_text(), (error, log.read_text())

        shared = {"project": "shop", "isolation": "shared",
                  "shared": {"target": "db", "epoch": 1, "column": "tenant_id", "columns": {"org": "id"}, "global": ["country"]},
                  "registered": {"issuer": "i", "table": "membership", "column": "subject", "tenant": "tenant_id", "roles": ROLES},
                  "signed": {"issuer": "signer", "roles": ROLES},
                  "members": [{"issuer": "signer", "subject": "banned", "tenant": "north", "roles": ["member"], "suspended": True}]}
        declared = prepare("pooled", shared)
        psql(GLOBAL + "".join(seed(tenant) for tenant in TENANTS), "pooled")
        redis = docker("run", "-d", "-p", "127.0.0.1::6379", REDIS)
        scope.callback(docker, "rm", "-f", "-v", redis)
        wait(lambda: "Ready to accept" in docker("logs", redis), "Redis")
        sharing = {"PG_GQL_REDIS_URL": f"redis://127.0.0.1:{port(redis, 6379)}", "PG_GQL_REDIS_KEY": secrets.token_hex(32), "PG_GQL_REDIS_TIMEOUT_MS": "500"}
        pooled = serve("pooled", declared, **sharing)
        alone = {}
        for tenant in TENANTS:
            own = prepare(tenant, {"project": "shop", "isolation": "database", "serves": tenant, "tenants": [{"id": tenant, "target": "db", "epoch": 1}],
                                   "members": [{"issuer": "i", "subject": tenant + "-user", "tenant": tenant, "roles": ROLES}]})
            psql(GLOBAL + seed(tenant), tenant)
            alone[tenant] = serve(tenant, own)

        def bearer(tenant, role, user=None, claimed=None, issuer="i"):
            return {"authorization": "Bearer " + signed(key, user or tenant + "-user", claimed, issuer, role)}

        def ask(url, tenant, query, role="member", variables=None, **who):
            return post(url + "/v1/graphql", {"query": query, **({"variables": variables} if variables else {})}, bearer(tenant, role, **who))

        def rows(database, tenant):
            out = {}
            for table in WATCHED:
                column = {"org": "id", "country": None}.get(table, "tenant_id")
                where = f"WHERE {column} = '{tenant}'" if column else ""
                out[table] = psql(f"SELECT coalesce(json_agg(t ORDER BY t::text), '[]') FROM {table} t {where}", database)
            # Its key is given out in order, and the order is not each tenant's own.
            out["note"] = psql(f"SELECT coalesce(json_agg(json_build_array(tenant_id, task_id, body) ORDER BY task_id, body), '[]') FROM note WHERE tenant_id = '{tenant}'", database)
            return out

        # Two servers that fail alike agree, and show nothing: these may, and no other.
        alike = set()

        def same(role, step):
            for tenant in TENANTS:
                found, expected = ask(pooled, tenant, step, role), ask(alone[tenant], tenant, step, role)
                assert found == expected, (tenant, role, step, found["body"], expected["body"])
                assert found["status"] == 200, (tenant, step, found)
                alike.update([(tenant, step)] if "errors" in found["body"] else [])

        # What one server kept in the Redis, another gives to the same tenant alone.
        role, step = next(read for read in READS if "@cached" in read[1])
        same(role, step)
        kept = lambda: int(docker("exec", redis, "redis-cli", "DBSIZE"))  # noqa: E731
        assert kept() == len(TENANTS), kept()
        beside = serve("pooled", declared, **sharing)
        time.sleep(0.5)
        for tenant in TENANTS:
            assert ask(beside, tenant, step, role) == ask(alone[tenant], tenant, step, role), tenant
        assert kept() == len(TENANTS), kept()
        assert docker("exec", redis, "redis-cli", "INFO", "stats").split("keyspace_hits:")[1].split()[0] == str(2 * len(TENANTS))

        differ = 0
        for role, step in READS:
            same(role, step)
            differ += len({json.dumps(ask(pooled, tenant, step, role)["body"]) for tenant in TENANTS}) > 1
        assert differ == len(READS), "a read no tenant's rows change shows nothing"
        # A pattern PostgreSQL fails on only once it meets the letters before its end:
        # failing on another tenant's rows, or on what was sampled of them, would tell of them.
        for database in ("pooled", *TENANTS):
            psql("ANALYZE", database)
        failed = 0
        for part in ("nor", "sou", "wes", "ome", "zzz"):
            pattern = json.dumps("%" + part + "\\")
            for role, step in [(role, "{ task(where: {title: {_like: %s}}, order_by: {id: asc}) { id } }" % pattern) for role in ("member", "flagged", "loose", "both")] + [
                    ("member", "{ note(where: {body: {_like: %s}}) { body } }" % pattern), ("member", "{ project(where: {tasks: {title: {_like: %s}}}) { id } }" % pattern),
                    ("member", "{ task_aggregate(where: {notes: {body: {_like: %s}}}) { aggregate { count } } }" % pattern),
                    ("member", "{ find_task(args: {part: \"task\"}, where: {title: {_like: %s}}) { id } }" % pattern),
                    ("member", "mutation { update_task(where: {title: {_like: %s}}, _set: {done: true}) { affected_rows } }" % pattern),
                    ("member", "mutation { delete_note(where: {task: {title: {_like: %s}}}) { affected_rows } }" % pattern)]:
                for tenant in TENANTS:
                    found, expected = ask(pooled, tenant, step, role)["body"], ask(alone[tenant], tenant, step, role)["body"]
                    assert found == expected, (tenant, role, step, found, expected)
                    failed += "errors" in found
        assert failed >= 3 * 6, failed
        for role, step in WRITES:
            same(role, step)
            for tenant in TENANTS:
                assert rows("pooled", tenant) == rows(tenant, tenant), (tenant, role, step)
            for role_, read in READS:
                same(role_, read.replace("@cached", "@cached(refresh: true)"))

        # A key that is taken, and a rule that asks for a flag only `south` has.
        taken, scoped = (next(step for _, step in WRITES if word in step) for word in ('"taken"', '"scoped"'))
        assert alike == {(tenant, taken) for tenant in TENANTS} | {("north", scoped), ("west", scoped)}, alike

        def data(answer):
            assert "errors" not in answer["body"], answer
            return answer["body"]["data"]

        def code(answer):
            return answer["body"]["errors"][0].get("extensions", {}).get("code") or answer["body"]["errors"][0]["message"]

        def untouched(attempt):
            before = {tenant: rows("pooled", tenant) for tenant in TENANTS}
            found = attempt()
            for tenant in TENANTS[1:]:
                assert rows("pooled", tenant) == before[tenant], (tenant, found)
            return found

        # Another's rows by name, by key, and by what one was given.
        named = '{ task_by_pk(tenant_id: "south", id: 2) { title } }'
        assert data(ask(pooled, "south", named))["task_by_pk"]["title"]
        assert data(ask(pooled, "north", named)) == {"task_by_pk": None}
        entity = 'query { _entities(representations: [{__typename: "task", tenant_id: "south", id: 2}]) { ... on task { title } } }'
        assert data(ask(pooled, "north", entity)) == {"_entities": [None]}
        assert data(ask(pooled, "south", entity))["_entities"][0]["title"]
        assert data(ask(pooled, "north", '{ task(where: {tenant_id: {_neq: "north"}}) { title } task_aggregate(where: {tenant_id: {_eq: "south"}}) { aggregate { count } } }')) \
            == {"task": [], "task_aggregate": {"aggregate": {"count": 0}}}
        ids = {tenant: data(ask(pooled, tenant, "{ task(order_by: {id: asc}, limit: 1) { globalId title } }"))["task"][0] for tenant in TENANTS}
        look = "query($id: String!) { task_by_global_id(globalId: $id) { title } }"
        assert data(ask(pooled, "south", look, variables={"id": ids["south"]["globalId"]}))["task_by_global_id"]["title"] == ids["south"]["title"]
        assert data(ask(pooled, "north", look, variables={"id": ids["south"]["globalId"]})) == {"task_by_global_id": None}
        assert "south" in global_id(ids["south"]["globalId"])[2:], global_id(ids["south"]["globalId"])
        page = "query($after: String) { task_page(first: 1, order_by: {id: asc}, after: $after) { items { title } nextCursor } }"
        cursor = data(ask(pooled, "south", page))["task_page"]["nextCursor"]
        assert code(ask(pooled, "north", page, variables={"after": cursor})) == "invalid-cursor"
        for attempt in ('mutation { update_task_by_pk(pk_columns: {tenant_id: "south", id: 2}, _set: {title: "x"}) { id } }',
                        'mutation { delete_task_by_pk(tenant_id: "south", id: 2) { id } }',
                        'mutation { insert_handle_one(object: {name: "south-handle", uses: 9}, on_conflict: {constraint: handle_pkey, update_columns: [uses]}) { uses } }'):
            assert set(data(untouched(lambda: ask(pooled, "north", attempt))).values()) == {None}, attempt
        for attempt in ('mutation { update_task(where: {tenant_id: {_eq: "south"}}, _set: {title: "x"}) { affected_rows } }',
                        'mutation { delete_task(where: {tenant_id: {_eq: "south"}}) { affected_rows } }'):
            assert [r["affected_rows"] for r in data(untouched(lambda: ask(pooled, "north", attempt))).values()] == [0], attempt
        # A row cannot be written as another's, nor given away.
        for attempt in ('mutation { insert_task_one(object: {id: 77, project_id: 1, title: "t", tenant_id: "south"}) { id } }',
                        'mutation { update_task(where: {}, _set: {tenant_id: "south"}) { affected_rows } }',
                        'mutation { insert_handle_one(object: {name: "h", account: "south"}) { name } }',
                        'mutation { insert_country_one(object: {code: "FI", name: "Finland"}) { code } }',
                        'mutation { update_org(where: {}, _set: {id: "south"}) { affected_rows } }'):
            assert code(untouched(lambda: ask(pooled, "north", attempt))) == "validation-failed", attempt

        # Who is in a tenant is the application's table's to say, at once.
        with_two = dict(user="two-user")
        psql("INSERT INTO membership VALUES ('two-user', 'north', 'member'), ('two-user', 'south', 'manager')", "pooled")
        names = "{ org { id } }"
        denied = lambda **who: ask(pooled, "north", names, **who)
        assert denied(**with_two)["status"] == 403, "which one?"
        for tenant in ("north", "south"):
            assert data(ask(pooled, tenant, names, claimed=tenant, **with_two)) == {"org": [{"id": tenant}]}
        for who in (dict(claimed="west", **with_two), dict(claimed="south"), dict(user="nobody"), dict(user="nobody", claimed="north"),
                    dict(claimed="north' OR '1'='1"), dict(claimed=""), dict(user="banned", claimed="north", issuer="signer"),
                    dict(user="anyone", issuer="signer")):
            answer = denied(**who)
            assert answer["status"] == 403 and "tenant_denied" in json.dumps(answer["body"]), (who, answer)
        assert data(denied(user="anyone", claimed="south", issuer="signer")) == {"org": [{"id": "south"}]}
        psql("DELETE FROM membership WHERE subject = 'two-user' AND tenant_id = 'south'", "pooled")
        assert ask(pooled, "south", names, claimed="south", **with_two)["status"] == 403
        # A tenant made while the server runs is served.
        psql("INSERT INTO org VALUES ('east', 'East'); INSERT INTO membership VALUES ('east-user', 'east', 'member')", "pooled")
        assert data(ask(pooled, "east", "{ org { id } task { id } }")) == {"org": [{"id": "east"}], "task": []}
        # Nobody without a tenant: not the administrator, not a caller who says one.
        secret = {"x-hasura-admin-secret": base["PG_GQL_ADMIN_SECRET"]}
        for headers in ({}, secret, {**secret, "x-hasura-role": "member", CLAIM: "south"}, {CLAIM: "south"}):
            assert post(pooled + "/v1/graphql", {"query": names}, headers)["status"] == 401, headers

        # What one tenant uses up, is told or is sent is not another's.
        for _ in range(5):
            data(ask(pooled, "north", "{ project { id } }", "manager"))
        assert code(ask(pooled, "north", "{ project { id } }", "manager")) == "rate-limit-exceeded"
        data(ask(pooled, "south", "{ project { id } }", "manager"))
        for tenant in ("north", "south"):
            assert data(ask(pooled, tenant, "{ whoami { seen } }")) == {"whoami": {"seen": tenant}}
        assert CALLS == [("north", "north"), ("south", "south")]
        for tenant in ("north", "south"):
            with urllib.request.urlopen(urllib.request.Request(pooled + "/api/v1/tasks", headers=bearer(tenant, "member")), timeout=10) as response:
                assert json.loads(response.read()) == data(ask(pooled, tenant, "{ task(order_by: {id: asc}) { id title } }"))["task"]
        watch = "subscription { task(order_by: {id: asc}) { title } }"
        sockets = {tenant: client(int(pooled.rsplit(":", 1)[1]), bearer(tenant, "member")) for tenant in ("north", "south")}
        for tenant, one in sockets.items():
            one.subscribe("1", watch)
            assert one.next("1")["data"] == data(ask(pooled, tenant, watch.replace("subscription", "query")))
        data(ask(pooled, "north", 'mutation { update_task(where: {id: {_eq: 2}}, _set: {title: "moved"}) { affected_rows } }'))
        assert "moved" in json.dumps(sockets["north"].next("1"))
        sockets["south"].silent(1)

        for tenant in ("north", "south"):
            sockets[tenant].subscribe("2", "subscription { task_stream(batch_size: 50, cursor: {initial_value: {id: 0}}) { id title } }")
        for tenant in ("north", "south"):
            assert sockets[tenant].next("2")["data"]["task_stream"] == data(ask(pooled, tenant, "{ task(order_by: {id: asc}) { id title } }"))["task"]

        # Many at once over two connections.
        mark = {tenant: data(ask(pooled, tenant, f'mutation {{ update_note(where: {{}}, _set: {{body: "{tenant}"}}) {{ affected_rows }} }}')) for tenant in TENANTS}
        assert all(found["update_note"]["affected_rows"] for found in mark.values()), mark

        def hammer(index):
            tenant = TENANTS[index % 3]
            if index % 7 == 0:
                data(ask(pooled, tenant, f'mutation {{ insert_note_one(object: {{task_id: 1, body: "{tenant}"}}) {{ body }} }}'))
            assert {row["body"] for row in data(ask(pooled, tenant, "{ note { body } }"))["note"]} == {tenant}

        with ThreadPoolExecutor(max_workers=12) as workers:
            list(workers.map(hammer, range(600)))

        # A role held in one tenant is not held in another.
        told = copy.deepcopy(shared)
        told["registered"]["role"] = "role"
        psql("INSERT INTO membership VALUES ('two-user', 'south', 'manager')", "pooled")
        strict = serve("pooled", write("told.json", told))
        assert data(ask(strict, "south", "{ project { id } }", "manager", **with_two))["project"]
        assert data(ask(strict, "north", names, **with_two)) == {"org": [{"id": "north"}]}
        assert ask(strict, "south", names, "member", claimed="south", **with_two)["status"] == 403

        # Callers with no identity see the tenants the application calls public, as a role
        # of their own, and exactly what a server of that tenant's alone shows them.
        GUEST = {"name": "guest", "select": [
            {"collection": "country", "columns": ["code"], "predicate": {}},
            {"collection": "project", "columns": ["id", "name"], "predicate": {}, "relationships": ["tasks"]},
            {"collection": "task", "columns": ["id", "title"], "predicate": {"done": {"_eq": False}}, "allow_aggregates": True, "relationships": ["project"]},
            {"collection": "note", "columns": ["task_id", "body"], "predicate": {}, "insert_columns": ["task_id", "body"]}]}
        greeted = copy.deepcopy(metadata)
        greeted["roles"].append(GUEST)
        psql("CREATE EXTENSION citext; CREATE TABLE published (org text PRIMARY KEY); INSERT INTO published VALUES ('north'), ('south');"
             "CREATE VIEW open_org AS SELECT org::citext AS id FROM published", "pooled")
        opened = copy.deepcopy(shared)
        opened["public"] = {"table": "open_org", "column": "id"}
        guests = {"PG_GQL_UNAUTHORIZED_ROLE": "guest", "PG_GQL_CORS_ORIGINS": "https://app.example"}
        public = serve("pooled", write("opened.json", opened), greeted, **guests)
        ask_as = lambda url, query, **headers: post(url + "/v1/graphql", {"query": query}, {name.replace("_", "-"): value for name, value in headers.items()})
        looks = ("{ country(order_by: {code: asc}) { code } }", "{ task(order_by: {id: asc}) { id title project { name } } task_aggregate { aggregate { count } } }",
                 "{ project(order_by: {id: asc}) { name tasks(order_by: {id: asc}) { title } } }", '{ task(where: {title: {_like: "%a%"}}, order_by: {id: asc}) { id } }')
        for tenant in ("north", "south"):
            own = prepare(tenant + "_open", {"project": "shop", "isolation": "database", "serves": tenant, "tenants": [{"id": tenant, "target": "db", "epoch": 1}],
                                             "members": []})
            psql(GLOBAL + seed(tenant), tenant + "_open")
            single = serve(tenant + "_open", own, greeted, **guests)
            psql(f"DELETE FROM project WHERE tenant_id = '{tenant}'; DELETE FROM task WHERE tenant_id = '{tenant}';" +
                 "".join(f"INSERT INTO {table} SELECT * FROM json_populate_recordset(NULL::{table}, $j${psql(f'SELECT json_agg(t) FROM {table} t', tenant + '_open')}$j$);" for table in ("project", "task")), "pooled")
            for query in looks:
                found = ask_as(public, query, **{CLAIM: tenant})
                assert data(found) == data(ask_as(single, query)) and (len(data(found)) and all(data(found).values())), (tenant, query, found)
            # Written as the column compares it, and known by its one name.
            assert data(ask_as(public, looks[1], **{CLAIM: tenant.upper()})) == data(ask_as(public, looks[1], **{CLAIM: tenant}))
        data(ask_as(public, 'mutation { insert_note_one(object: {task_id: 1, body: "hello"}) { body } }', **{CLAIM: "SOUTH"}))
        assert psql("SELECT tenant_id FROM note WHERE body = 'hello'", "pooled") == "south"
        # Not one that is not public, is none at all, or is not said; and nobody who shows anything else.
        for headers, status in (({CLAIM: "west"}, 403), ({CLAIM: "nowhere"}, 403), ({CLAIM: ""}, 403), ({}, 403), ({CLAIM: "north, south"}, 403), ({CLAIM: "' OR true --"}, 403),
                                ({CLAIM: "north", "x-hasura-role": "member"}, 401), ({CLAIM: "north", **secret}, 401), ({CLAIM: "north", "authorization": "Bearer x"}, 401)):
            found = post(public + "/v1/graphql", {"query": looks[1]}, headers)
            assert found["status"] == status and "data" not in found["body"], (headers, found)
        listen = int(public.rsplit(":", 1)[1])
        connection = http.client.HTTPConnection("127.0.0.1", listen, timeout=10)
        connection.putrequest("POST", "/v1/graphql")
        for name, value in ((CLAIM, "north"), (CLAIM, "south"), ("content-type", "application/json"), ("content-length", "2")):
            connection.putheader(name, value)
        connection.endheaders(b"{}")
        assert connection.getresponse().status == 403
        connection.close()
        # A member's tenant is their token's or their row's, whatever the header says.
        named_other = post(public + "/v1/graphql", {"query": names}, {**bearer("north", "member"), CLAIM: "south"})
        assert data(named_other) == {"org": [{"id": "north"}]}, named_other
        assert post(public + "/v1/graphql", {"query": "{ project { owner } }"}, {CLAIM: "north"})["body"].get("errors")
        with urllib.request.urlopen(urllib.request.Request(public + "/api/v1/tasks", headers={CLAIM: "south"}), timeout=10) as response:
            assert json.loads(response.read()) == data(ask_as(public, "{ task(order_by: {id: asc}) { id title } }", **{CLAIM: "south"}))["task"]
            assert "no-store" in response.headers["cache-control"], response.headers
        with urllib.request.urlopen(urllib.request.Request(public + "/v1/graphql", method="OPTIONS", headers={
                "origin": "https://app.example", "access-control-request-method": "POST"}), timeout=10) as response:
            assert CLAIM in response.headers["access-control-allow-headers"], response.headers
        visitors = {tenant: client(listen, {CLAIM: tenant}) for tenant in ("north", "south")}
        for tenant, one in visitors.items():
            one.subscribe("1", watch)
            assert one.next("1")["data"] == data(ask_as(public, watch.replace("subscription", "query"), **{CLAIM: tenant}))
        data(ask(public, "north", 'mutation { update_task(where: {id: {_eq: 2}}, _set: {title: "seen", done: false}) { affected_rows } }'))
        assert "seen" in json.dumps(visitors["north"].next("1"))
        visitors["south"].silent(1)
        # One the application takes back is gone at the next request.
        psql("DELETE FROM published WHERE org = 'north'", "pooled")
        assert ask_as(public, looks[0], **{CLAIM: "north"})["status"] == 403
        assert ask_as(public, looks[0], **{CLAIM: "south"})["status"] == 200
        refused("PublicTenantsUnreadable", write("edited.json", {**opened, "public": {"table": "open_orgs", "column": "id"}}), greeted, **guests)
        refused("InvalidTenancyManifest", write("edited.json", {**opened, "public": {"table": 'a"b', "column": "id"}}), greeted, **guests)

        # What cannot be held to a tenant is not served.
        def changed(edit):
            out = copy.deepcopy(metadata)
            edit(out)
            return out

        member = lambda m, table: next(g for g in m["roles"][0]["select"] if g["collection"] == table)
        without = lambda edit: write("edited.json", (lambda m: (edit(m), m)[1])(copy.deepcopy(shared)))
        psql("CREATE TABLE stray (id int PRIMARY KEY); CREATE FUNCTION wipe() RETURNS SETOF task LANGUAGE sql VOLATILE AS 'DELETE FROM task RETURNING *'", "pooled")
        refused("TableWithoutTenant", declared, changed(lambda m: m["tables"].append("stray")))
        refused("TableWithoutTenant", without(lambda m: m["shared"].pop("global")))
        refused("UnknownTenantTable", without(lambda m: m["shared"]["global"].append("taks")))
        refused("GlobalTableWritten", declared, changed(lambda m: member(m, "country").update(update_columns=["name"], update_filter={})))
        refused("GlobalTableWritten", without(lambda m: m["shared"]["global"].append("note")))
        refused("TenantPreset", declared, changed(lambda m: member(m, "note").update(insert_session_presets={}, insert_presets={"tenant_id": "south"})))
        refused("TenantPreset", declared, changed(lambda m: member(m, "note").update(insert_session_presets={"tenant_id": "x-hasura-other"})))
        refused("FunctionWithoutSession", declared, changed(lambda m: m["functions"].append({"name": "wipe", "exposed_as": "mutation"})))
        refused("TenantNativeQuery", declared, changed(lambda m: m.update(
            logical_models=[{"name": "row", "fields": [{"name": "id", "type": "Int"}]}],
            native_queries=[{"name": "all_tasks", "sql": "SELECT id FROM task", "returns": "row"}])))
        refused("AnonymousRoleNeedsTenant", declared, changed(lambda m: m["roles"].append(
            {"name": "guest", "select": [{"collection": "country", "columns": ["code"], "predicate": {}}]})), PG_GQL_UNAUTHORIZED_ROLE="guest")
        refused("InvalidTenancyManifest", without(lambda m: m.pop("shared")))
        refused("InvalidTenancyManifest", without(lambda m: m["registered"].pop("tenant")))
        refused("IsolationMismatch", write("one.json", {"project": "shop", "isolation": "database", "serves": "north",
                                                       "tenants": [{"id": "north", "target": "db", "epoch": 1}]}))
        print(f"shared rows passed: {len(TENANTS)} tenants, {len(READS)} reads and {len(WRITES)} writes as in a database of their own")


def signed(key, user, claimed, issuer, role):
    encode = lambda value: base64.urlsafe_b64encode(value).rstrip(b"=")
    claims = {"x-hasura-default-role": role, "x-hasura-allowed-roles": [role], "x-hasura-user-id": user}
    if claimed is not None:
        claims[CLAIM] = claimed
    text = encode(b'{"alg":"HS256"}') + b"." + encode(json.dumps({
        "iss": issuer, "aud": "a", "sub": user, "exp": int(time.time()) + 3600, "https://hasura.io/jwt/claims": claims}).encode())
    return (text + b"." + encode(hmac.new(key.encode(), text, hashlib.sha256).digest())).decode()


if __name__ == "__main__":
    main()
