"""Events and asynchronous actions of tenants that share tables: one server
sends every tenant's, each under the name its row or its caller has, and a
failover, a repeated setup and an old control schema lose or misname none.

    zig build && python3 test/event/shared_effects_e2e.py
"""
import contextlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test/replay", "test/cli", "test/event"):
    sys.path.insert(0, str(ROOT / directory))
from tenant_isolation_e2e import token  # noqa: E402
from tenant_effects_e2e import FAILING, Hook, named, sent  # noqa: E402
import replay  # noqa: E402

BIN = ROOT / "zig-out/bin"
DDL = """
CREATE TABLE org (id text PRIMARY KEY, name text NOT NULL);
CREATE TABLE membership (subject text, tenant_id text, PRIMARY KEY (subject, tenant_id));
CREATE TABLE country (code text PRIMARY KEY);
CREATE TABLE todo (tenant_id text NOT NULL, id int, title text NOT NULL, PRIMARY KEY (tenant_id, id));
INSERT INTO org VALUES ('north', 'North'), ('south', 'South');
INSERT INTO membership VALUES ('north-user', 'north'), ('south-user', 'south'), ('two-user', 'north'), ('two-user', 'south');
"""
TENANT = "x-pggql-tenant"


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Hook)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    hook = f"http://127.0.0.1:{server.server_address[1]}"
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        scope.callback(server.shutdown)
        directory = Path(temporary)
        password, secret, key = secrets.token_hex(16), secrets.token_hex(32), secrets.token_hex(32)
        db = replay.docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(replay.docker, "rm", "-f", "-v", db)
        replay.wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0, "PostgreSQL")
        db_port = replay.port(db, 5432)

        def psql(sql, database="shared"):
            done = subprocess.run(["docker", "exec", "-i", db, "psql", "-qAt", "-v", "ON_ERROR_STOP=1", "-U", "pggql", "-d", database],
                                  input=sql, capture_output=True, text=True, timeout=60)
            assert done.returncode == 0, (sql, done.stderr)
            return done.stdout.strip()

        def write(name, value):
            path = directory / name
            path.write_text(value if isinstance(value, str) else json.dumps(value))
            return path

        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        base = dict(clean, PG_GQL_DB_PORT=db_port, PG_GQL_DB_PASSWORD=password, PG_GQL_ADMIN_SECRET=secret, PG_GQL_LISTEN_HOST="127.0.0.1",
                    PG_GQL_JWT_HS256_KEY=key, PG_GQL_JWT_ISSUER="i", PG_GQL_JWT_AUDIENCE="a", PG_GQL_POOL_SIZE="4")

        def manifest(epoch):
            return write(f"tenancy-{epoch}.json", {
                "project": "shop", "isolation": "shared",
                "shared": {"target": "db", "epoch": epoch, "column": "tenant_id", "columns": {"org": "id"}, "global": ["country"]},
                "registered": {"issuer": "i", "table": "membership", "column": "subject", "tenant": "tenant_id", "roles": ["member"]}})

        def cli(*args):
            done = subprocess.run([str(a) for a in (BIN / "pg-gql", *args)], capture_output=True, text=True, timeout=60, env=dict(clean, PGPASSWORD=password))
            assert done.returncode == 0, (args, done.stdout, done.stderr[-1500:])

        # The payload keeps the title alone: whose a row is must not depend on it.
        only = {"payload": ["title"]}
        project = {
            "version": 1, "tables": ["org", "membership", "country", "todo"],
            "event_triggers": [
                {"name": "todo_changed", "table": "todo", "insert": only, "update": only, "delete": only, "manual": True,
                 "url": hook + "/todo", "retries": 50, "retry_interval_seconds": 1},
                {"name": "org_renamed", "table": "org", "update": {"columns": ["name"]}, "url": hook + "/org"},
                {"name": "country_added", "table": "country", "insert": {}, "url": hook + "/country", "manual": True}],
            "action_types": [{"name": "Done", "kind": "object", "fields": [{"name": "ok", "type": "Boolean!"}]}],
            "actions": [{"name": "later", "operation": "mutation", "kind": "asynchronous", "output": "Done", "url": hook + "/later",
                         "forward_client_headers": True, "roles": ["member"]}],
            "roles": [{"name": "member", "select": [
                {"collection": "org", "columns": ["id", "name"], "predicate": {}, "update_columns": ["name"]},
                {"collection": "todo", "columns": ["id", "title"], "predicate": {}, "insert_columns": ["id", "title"],
                 "update_columns": ["title"], "allow_delete": True}]}]}
        metadata = write("metadata.json", project)
        psql("CREATE DATABASE app", "pggql")
        psql("CREATE DATABASE shared", "pggql")
        psql(DDL, "app")
        catalog = directory / "catalog.json"
        done = subprocess.run([BIN / "pg-gql-server"], capture_output=True, timeout=60, env=dict(
            clean, PG_GQL_DB_PORT=db_port, PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app", PG_GQL_EXPORT_SCHEMA_FILE=str(catalog),
            PG_GQL_METADATA_FILE=str(write("plain.json", {"version": 1, "tables": project["tables"]}))))
        assert done.returncode == 0, done.stderr
        targets = write("targets.json", {"db": {"host": "127.0.0.1", "port": int(db_port), "user": "pggql", "database": "shared"}})
        first = manifest(1)
        cli("setup", first, targets)
        releases = directory / "migrations"
        releases.mkdir()
        (releases / "0001_init.sql").write_text(DDL)
        # Written as if each tenant had a server, which the server must notice.
        cli("event-triggers", metadata, catalog, releases, "0002_events")
        cli("migrate", first, targets, releases)

        def start(tenancy):
            port, management = replay.free_port(), replay.free_port()
            log = directory / f"server-{port}.log"
            with log.open("w") as sink:
                process = subprocess.Popen([BIN / "pg-gql-server"], stdout=sink, stderr=sink, env=dict(
                    base, PG_GQL_DB_NAME="shared", PG_GQL_METADATA_FILE=str(metadata), PG_GQL_TENANCY_PATH=str(tenancy),
                    PG_GQL_LISTEN_PORT=port, PG_GQL_MANAGEMENT_PORT=management))
            scope.callback(process.wait, timeout=30)
            scope.callback(process.kill)
            replay.wait(lambda: process.poll() is not None or replay.http_ok(f"http://127.0.0.1:{management}/healthz"), "server")
            return process, port, management, log

        def refused(error, tenancy):
            process, _, _, log = start(tenancy)
            assert process.poll() is not None and error in log.read_text(), log.read_text()[-2000:]

        def serve(tenancy):
            process, port, management, log = start(tenancy)
            assert process.poll() is None, log.read_text()[-2000:]

            def call(url, body, headers, status):
                request = urllib.request.Request(url, data=None if body is None else json.dumps(body).encode(), headers=headers)
                try:
                    with urllib.request.urlopen(request, timeout=30) as response:
                        code, text = response.status, response.read()
                except urllib.error.HTTPError as answer:
                    code, text = answer.code, answer.read()
                assert code == status, (url, body, code, text)
                return text

            def operator(path, body=None, status=200):
                return json.loads(call(f"http://127.0.0.1:{management}{path}", body, {"x-hasura-admin-secret": secret}, status))

            def metrics():
                return call(f"http://127.0.0.1:{management}/metrics", None, {"x-hasura-admin-secret": secret}, 200).decode()

            def ask(tenant, query, user=None, failing=False):
                answer = json.loads(call(f"http://127.0.0.1:{port}/v1/graphql", {"query": query}, {
                    "authorization": "Bearer " + token(key, user or tenant, tenant if user else None), "content-type": "application/json",
                    TENANT: "south", "x-hasura-forged": "yes"}, 200))
                assert bool(answer.get("errors")) == failing, answer
                return answer.get("data")

            def stop():
                process.kill()
                process.wait()

            return ask, operator, metrics, stop

        refused("EventTriggerStale", first)
        cli("event-triggers", metadata, catalog, releases, "0003_events", "--tenancy", first)
        # What an earlier release set up overwrote the row's tenant.
        kept = psql("SELECT pg_get_functiondef('pggql_control.stamp()'::regprocedure)")
        psql("CREATE OR REPLACE FUNCTION pggql_control.stamp() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS "
             "$$ BEGIN NEW.tenant := (SELECT p.tenant FROM pggql_control.placement p WHERE p.scope IN (NEW.scope, '') LIMIT 1); RETURN NEW; END $$")
        psql((releases / "0003_events.sql").read_text())
        refused("run `pg-gql setup`", first)
        cli("setup", first, targets)
        assert psql("SELECT pg_get_functiondef('pggql_control.stamp()'::regprocedure)") == kept
        cli("migrate", first, targets, releases)

        ask, operator, metrics, stop = serve(first)

        def names(path, since=0):
            """(tenant named, operation, title) of what was sent to `path`."""
            out = []
            for headers, body in sent(path)[since:]:
                row = body["event"]["data"]["new"] or body["event"]["data"]["old"]
                out.append((*named(headers, TENANT), body["event"]["op"], row.get("title")))
            return out

        def reached(path, since, *expected):
            replay.wait(lambda: len(sent(path)) >= since + len(expected), f"{len(expected)} calls to {path}")
            time.sleep(0.3)
            assert sorted(names(path, since)) == sorted(expected), names(path, since)

        # The same key in two tenants, written by each and by SQL of neither.
        for tenant in ("north", "south"):
            ask(tenant, 'mutation { insert_todo_one(object: {id: 1, title: "%s first"}) { id } }' % tenant)
        psql("INSERT INTO todo VALUES ('north', 2, 'north sql'), ('south', 2, 'south sql')")
        for tenant in ("north", "south"):
            ask(tenant, 'mutation { update_todo(where: {id: {_eq: 1}}, _set: {title: "%s second"}) { affected_rows } }' % tenant)
            ask(tenant, "mutation { delete_todo(where: {id: {_eq: 2}}) { affected_rows } }")
        expected = [(t, *what) for t in ("north", "south") for what in (
            ("INSERT", f"{t} first"), ("INSERT", f"{t} sql"), ("UPDATE", f"{t} second"), ("DELETE", f"{t} sql"))]
        reached("/todo", 0, *expected)
        written = [body for _, body in sent("/todo") if body["event"]["op"] == "UPDATE"]
        assert {b["event"]["session_variables"]["x-hasura-tenant-id"] for b in written} == {"north", "south"}
        assert all("tenant_id" not in json.dumps(b["event"]["data"]) for b in written), written
        # Whose row it is stands under another column's name, and some rows are nobody's.
        ask("south", 'mutation { update_org(where: {}, _set: {name: "Far south"}) { affected_rows } }')
        psql("INSERT INTO country VALUES ('NO')")
        replay.wait(lambda: sent("/org") and sent("/country"), "the other tables' events")
        assert named(sent("/org")[0][0], TENANT) == ["south"] and len(sent("/org")) == 1
        assert named(sent("/country")[0][0], TENANT) == []

        # A row that changes hands tells its new tenant's name.
        seen = len(sent("/todo"))
        psql("UPDATE todo SET tenant_id = 'south', id = 5, title = 'moved' WHERE tenant_id = 'north' AND id = 1")
        reached("/todo", seen, ("south", "UPDATE", "moved"))

        # An asynchronous call is its caller's: the tenant's name goes with it, no
        # header can say another, and one who is in both tenants reads it in one.
        calls = {t: ask(t, "mutation { later }", user="two")["later"] for t in ("north", "south")}
        look = lambda tenant, of: ask(tenant, '{ later(id: "%s") { output { ok } } }' % calls[of], user="two")["later"]  # noqa: E731
        for tenant, other in (("north", "south"), ("south", "north")):
            replay.wait(lambda: (look(tenant, tenant) or {}).get("output") == {"ok": True}, "the call's answer")
            assert look(tenant, other) is None
        assert sorted((named(h, TENANT), b["session_variables"]["x-hasura-tenant-id"]) for h, b in sent("/later")) \
            == [(["north"], "north"), (["south"], "south")]
        assert all(not named(h, "x-hasura-forged") for h, _ in sent("/later"))
        # Not only by the session kept with it: a session need not say the tenant.
        psql(f"UPDATE pggql_control.action_call SET session = (SELECT session FROM pggql_control.action_call WHERE id = '{calls['north']}')")
        assert look("north", "south") is None and look("north", "north")
        assert psql("SELECT string_agg(tenant, ',' ORDER BY tenant) FROM pggql_control.action_call") == "north,south"

        # The operator sees whose each is, and acts for one.
        listed = operator("/events?tenant=north&limit=500")
        assert {e["tenant"] for e in listed["events"]} == {"north"} and len(listed["events"]) == 4, listed
        assert sum(c["events"] for c in listed["counts"]) == 4
        assert operator("/events?tenant=no%72th&limit=500") == listed
        assert {e["tenant"] for e in operator("/events?limit=500")["events"]} == {"north", "south", None}
        manual = {"trigger": "todo_changed", "payload": {"title": "by hand"}}
        operator("/events/invoke", manual, status=400)
        operator("/events/invoke", {**manual, "tenant": ""}, status=400)
        operator("/events/invoke", {"trigger": "country_added", "payload": {}, "tenant": "north"}, status=400)
        seen = len(sent("/todo"))
        made = operator("/events/invoke", {**manual, "tenant": "north"})["event_id"]
        reached("/todo", seen, ("north", "MANUAL", "by hand"))
        replay.wait(lambda: operator(f"/events/{made}")["event"]["status"] == "delivered", "the manual event")
        assert operator(f"/events/{made}")["event"]["tenant"] == "north"
        operator(f"/events/{made}/redeliver", {})
        reached("/todo", seen, *[("north", "MANUAL", "by hand")] * 2)
        operator("/events/invoke", {"trigger": "country_added", "payload": {}})
        replay.wait(lambda: len(sent("/country")) == 2, "a manual event that is nobody's")

        # Setup is run at every release. What is still to be sent stays so.
        FAILING.update(("/todo", "/later"))
        psql("INSERT INTO todo VALUES ('north', 7, 'waiting'), ('south', 7, 'waiting')")
        replay.wait(lambda: psql("SELECT bool_and(tries > 0) FROM pggql_control.event WHERE new ->> 'title' = 'waiting'") == "t", "failed attempts")
        psql("INSERT INTO pggql_control.action_call (action, role, session, payload, tenant) VALUES ('undeclared', 'member', '{}', '{}', 'south')")
        waiting = "SELECT string_agg(tenant || ' ' || status, ',' ORDER BY tenant) FROM pggql_control.event WHERE new ->> 'title' = 'waiting'"
        cli("setup", first, targets)
        assert set(psql(waiting).replace("sending", "pending").split(",")) == {"north pending", "south pending"}, psql(waiting)
        assert psql("SELECT status FROM pggql_control.action_call WHERE action = 'undeclared'") == "pending"
        assert 'pg_gql_event_backlog_readable 1' in metrics()

        # After a failover the server left behind sends, stores and tells nothing.
        second = manifest(2)
        cli("setup", second, targets)
        time.sleep(1.5)
        FAILING.clear()
        seen = len(sent("/todo"))
        time.sleep(2)
        assert len(sent("/todo")) == seen and "pending" in psql(waiting)
        ask("north", "mutation { later }", user="two", failing=True)
        assert look("north", "north") is None
        assert operator("/events")["events"] == []
        operator("/events/invoke", {**manual, "tenant": "north"}, status=409)
        stop()
        ask, operator, metrics, stop = serve(second)
        reached("/todo", seen, ("north", "INSERT", "waiting"), ("south", "INSERT", "waiting"))
        assert look("north", "north")
        replay.wait(lambda: psql(waiting) == "north delivered,south delivered", "delivery by the server in charge")

        # A tenant that leaves can be cleared away alone.
        before = int(psql("SELECT count(*) FROM pggql_control.event WHERE tenant = 'south'"))
        gone = operator("/events/prune", {"older_than_seconds": 0, "tenant": "north"})["removed"]
        assert gone == 6 and psql("SELECT count(*) FROM pggql_control.event WHERE tenant = 'north'") == "0", gone
        assert int(psql("SELECT count(*) FROM pggql_control.event WHERE tenant = 'south'")) == before > 0
        stop()

        # The undo script puts back what the metadata before it asked for, as shared.
        fewer = dict(project, event_triggers=project["event_triggers"][:1])
        cli("event-triggers", metadata, catalog, releases, "0004_events", "--previous", write("fewer.json", fewer), "--tenancy", first)
        undo = (releases / "0004_events.down.sql").read_text()
        assert undo.count('"tenant_id"::pg_catalog.text') == 3 and "org_renamed" not in undo, undo
    print("shared effects passed: named events and calls, a caller in two tenants, the operator, repeated setup, failover")


if __name__ == "__main__":
    main()
