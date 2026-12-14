"""Database events (G5.04): what pg-gql captures beside what v2 captures, for
the same writes by the same triggers' declarations.

    zig build && python3 test/event/capture_compare.py
"""
import json
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
import replay  # noqa: E402

SEED = """CREATE TABLE todo (id serial PRIMARY KEY, title text NOT NULL, n numeric, doc json, note text);
INSERT INTO todo (title, n, doc) VALUES ('a', 1.50, '{"z":1,"a":2}'), ('b', NULL, NULL), ('c', 3, NULL);"""

# v2's name, and the same declaration for pg-gql.
TRIGGERS = {
    "watched": {"insert": {}, "update": {"columns": ["title", "doc"]}, "delete": {}},
    "narrow": {"insert": {"payload": ["title"]}, "update": {"columns": ["n"], "payload": ["id", "n"]}},
    "whole": {"update": {}},
    "bare": {"update": {"columns": ["title"], "payload": []}},
}
# Writes that reach the database without either engine.
EXTERNAL = [
    "BEGIN; INSERT INTO todo (title) VALUES ('rolled back'); DELETE FROM todo; ROLLBACK;",
    "UPDATE todo SET note = 'x';",
    "UPDATE todo SET title = title, n = n;",
    "UPDATE todo SET n = 1.5 WHERE id = 1;",
    "UPDATE todo SET n = 2 WHERE id = 1;",
    "UPDATE todo SET doc = '{\"a\":3}' WHERE id = 1;",
    # The same value in other text.
    "UPDATE todo SET doc = '{\"a\": 3}' WHERE id = 1;",
    "INSERT INTO todo (title) SELECT 'bulk ' || i FROM generate_series(1, 20) i;",
    "UPDATE todo SET title = upper(title) WHERE title LIKE 'bulk%';",
    "DELETE FROM todo WHERE id = 2 OR title LIKE 'BULK 1%';",
    "TRUNCATE todo;",
    "INSERT INTO todo (id, title) VALUES (1, 'again'), (3, 'c');",
    # A session an outside writer states for itself is kept, as v2 keeps it.
    "BEGIN; SET LOCAL hasura.\"user\" = '{\"x-hasura-user-id\":\"9\"}'; UPDATE todo SET title = 'said' WHERE id = 3; COMMIT;",
]
MUTATIONS = [
    {"name": "insert", "query": 'mutation { insert_todo(objects: [{id: 100, title: "api", n: 10.25}]) { affected_rows } }'},
    {"name": "update as a role", "query": 'mutation { update_todo(where: {id: {_eq: 1}}, _set: {title: "u"}) { affected_rows } }',
     "headers": {"x-hasura-role": "user", "x-hasura-user-id": "7"}},
    {"name": "delete", "query": "mutation { delete_todo(where: {id: {_eq: 100}}) { affected_rows } }"},
    {"name": "refused", "query": 'mutation { insert_todo(objects: [{id: 101, title: "x"}, {id: 101, title: "y"}]) { affected_rows } }'},
]
# Asked last, so that both engines have done everything else.
DONE = {"name": "done", "query": "{ todo(order_by: {id: asc}) { id title } }"}
FIELDS = "old, new, session"


def main():
    state = {}

    def psql(database, sql):
        done = subprocess.run(["docker", "exec", "-i", state["db"], "psql", "-qAt", "-v", "ON_ERROR_STOP=1", "-U", "pggql",
                               "-d", database], input=sql, text=True, capture_output=True, timeout=60)
        assert done.returncode == 0, (database, sql, done.stderr)
        return done.stdout

    def prepare(admin, environment):
        state["db"] = replay.docker("ps", "-q", "--filter", "publish=" + environment["PG_GQL_DB_PORT"])
        admin({"type": "pg_track_table", "args": {"source": "default", "table": "todo"}})
        for name, operations in TRIGGERS.items():
            arguments = {"source": "default", "name": name, "table": "todo", "webhook": "http://127.0.0.1:9/none"}
            for op, declared in operations.items():
                arguments[op] = {"columns": declared.get("columns", "*")}
                if "payload" in declared:
                    arguments[op]["payload"] = declared["payload"]
            admin({"type": "pg_create_event_trigger", "args": arguments})
        permission = {"columns": ["id", "title"], "filter": {}}
        admin({"type": "pg_create_select_permission", "args": {"source": "default", "table": "todo", "role": "user", "permission": permission}})
        admin({"type": "pg_create_update_permission", "args": {"source": "default", "table": "todo", "role": "user",
                                                               "permission": {"columns": ["title"], "filter": {}}}})
        metadata = {"version": 1, "tables": ["todo"],
                    "event_triggers": [dict(operations, name=name, table="todo") for name, operations in TRIGGERS.items()],
                    "roles": [{"name": "user", "select": [{"collection": "todo", "columns": ["id", "title"], "predicate": {},
                                                           "update_columns": ["title"]}]}]}
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            migrations = directory / "migrations"
            migrations.mkdir()
            # The harness has already set the database up as this project's.
            files = {"targets": {"main": {"host": "127.0.0.1", "port": int(environment["PG_GQL_DB_PORT"]), "user": "pggql",
                                          "database": "zig"}},
                     "metadata": metadata}
            for name, value in files.items():
                (directory / name).write_text(json.dumps(value))

            def run(*args, **more):
                done = subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=60,
                                      env=dict(environment, PGPASSWORD=environment["PG_GQL_DB_PASSWORD"], **more))
                assert done.returncode == 0, done.stdout + done.stderr[-2000:]

            cli = ROOT / "zig-out/bin/pg-gql"
            run(ROOT / "zig-out/bin/pg-gql-server", PG_GQL_EXPORT_SCHEMA_FILE=str(directory / "catalog"))
            run(cli, "event-triggers", directory / "metadata", directory / "catalog", migrations, "0001_events")
            run(cli, "migrate", ROOT / "test/fixtures/project.json", directory / "targets", migrations)
        for sql in EXTERNAL:
            psql("hge", sql)
            psql("zig", sql)
        return metadata

    post = replay.post

    def recorded(url, body, headers, *args, **options):
        out = post(url, body, headers, *args, **options)
        if body.get("query") == DONE["query"] and url.endswith("/v1/graphql"):
            engine = "zig" if "hge" in state else "hge"
            if engine == "hge":
                sql = ("SELECT json_build_array(trigger_name, payload->>'op', payload->'data'->'old', payload->'data'->'new', "
                       "payload->'session_variables') FROM hdb_catalog.event_log")
            else:
                sql = ("SELECT json_build_array(trigger_name, op, coalesce(old::json, 'null'), coalesce(new::json, 'null'), "
                       "coalesce(session::json, 'null')) FROM pggql_control.event")
            state[engine] = sorted(json.dumps(json.loads(line), sort_keys=True) for line in psql(engine, sql).splitlines())
        return out

    replay.post = recorded
    cases = [dict({"headers": {}}, **spec) for spec in MUTATIONS + [DONE]]
    try:
        observed = replay.run_engines(cases, None, SEED, lambda metadata, admin: None, prepare)
    finally:
        replay.post = post

    for spec in MUTATIONS + [DONE]:
        old, new = (observed[spec["name"]][e]["body"] for e in ("hasura", "zig"))
        assert bool(old.get("errors")) == bool(new.get("errors")) == (spec["name"] == "refused"), (spec["name"], old, new)
    assert observed["done"]["hasura"]["body"] == observed["done"]["zig"]["body"]
    old, new = state["hge"], state["zig"]
    missing, extra = list(old), []
    for event in new:
        if event in missing:
            missing.remove(event)
        else:
            extra.append(event)
    assert not missing and not extra, "v2 only:\n%s\npg-gql only:\n%s" % ("\n".join(missing[:8]), "\n".join(extra[:8]))
    ops = sorted({(json.loads(e)[0], json.loads(e)[1]) for e in new})
    assert len(ops) == 7 and len(new) > 100, (ops, len(new))
    print(f"ok: {len(new)} events from {len(EXTERNAL)} external scripts and {len(MUTATIONS)} mutations, as v2 captured them")


if __name__ == "__main__":
    main()
