"""Event delivery (G5.05): what a webhook is sent by pg-gql beside what v2
sends it, for the same writes: bodies, headers, retries, what counts as
delivered, a request transform, manual invocation and redelivery.

    zig build && python3 test/event/delivery_compare.py
"""
import json
import re
import subprocess
import sys
import tempfile
import threading
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
import replay  # noqa: E402

SEED = "CREATE TABLE todo (id serial PRIMARY KEY, title text NOT NULL, n numeric);"
GOT = []
LOCK = threading.Lock()


class Hook(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def receive(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        engine, name = self.path.strip("/").split("/")
        with LOCK:
            GOT.append((engine, name, self.command, {k.lower(): v for k, v in self.headers.items()}, body))
            seen = sum(e == engine and n == name for e, n, _, _, _ in GOT)
        status, extra = {
            "fail": (500, {}), "fourxx": (400, {}), "redirect": (302, {"location": f"/{engine}/ok"}),
            "once": (500 if seen == 1 else 200, {}), "created": (201, {}), "nothing": (204, {}),
            # Asks to be called later, more often than the declared retries.
            "later": (429, {"Retry-After": "1"}) if seen < 4 else (200, {}), "asked": (200, {"Retry-After": "2"}),
        }.get(name, (200, {}))
        data = b"" if status == 204 else b'{"ok":true}'
        self.send_response(status)
        for key, value in extra.items():
            self.send_header(key, value)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_POST = do_PUT = receive


# Trigger name to declared retries.
TRIGGERS = {"ok": 0, "fail": 2, "once": 3, "fourxx": 1, "redirect": 0, "created": 0, "nothing": 0, "later": 1,
            "asked": 3, "shaped": 0}
TRANSFORM = {"method": "PUT", "url": "{{$base_url}}", "add_headers": {"x-title": "{{$body.event.data.new.title}}"},
             "body": '{"id": {{$body.event.data.new.id}}, "trigger": {{$body.trigger.name}}, "op": {{$body.event.op}}}'}
WRITES = ["INSERT INTO todo (title, n) VALUES ('a', 1.50)"]
DONE = {"name": "done", "query": "{ todo(order_by: {id: asc}) { id title } }", "headers": {}}


def normal(request):
    """What one engine sent, without what no two sends share."""
    _, name, method, headers, body = request
    body = dict(body)
    if "event" in body:
        assert re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d{1,5}[1-9]|\.[1-9])?", body.pop("created_at")), request
        body.pop("id")
        body["event"] = {k: v for k, v in body["event"].items() if k != "trace_context"}
    kept = {k: headers[k] for k in ("content-type", "x-static", "x-title") if k in headers}
    return json.dumps([name, method, kept, body], sort_keys=True)


def main():
    server = ThreadingHTTPServer(("0.0.0.0", 0), Hook)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    hook_port = server.server_address[1]
    management = replay.free_port()
    state = {}

    def psql(database, sql):
        done = subprocess.run(["docker", "exec", "-i", state["db"], "psql", "-qAt", "-v", "ON_ERROR_STOP=1", "-U", "pggql",
                               "-d", database], input=sql, text=True, capture_output=True, timeout=60)
        assert done.returncode == 0, (database, sql, done.stderr)
        return done.stdout.strip()

    def prepare(admin, environment):
        state["db"] = replay.docker("ps", "-q", "--filter", "publish=" + environment["PG_GQL_DB_PORT"])
        state["admin"], state["secret"] = admin, environment["PG_GQL_ADMIN_SECRET"]
        admin({"type": "pg_track_table", "args": {"source": "default", "table": "todo"}})
        declared = []
        for name, retries in TRIGGERS.items():
            arguments = {"source": "default", "name": name, "table": "todo", "insert": {"columns": "*"}, "enable_manual": True,
                         "webhook": f"http://host.docker.internal:{hook_port}/v2/{name}",
                         "retry_conf": {"num_retries": retries, "interval_sec": 1, "timeout_sec": 10},
                         "headers": [{"name": "x-static", "value": "s"}]}
            entry = {"name": name, "table": "todo", "insert": {}, "manual": True, "url": f"http://127.0.0.1:{hook_port}/zig/{name}",
                     "retries": retries, "retry_interval_seconds": 1, "timeout_seconds": 10,
                     "headers": [{"name": "x-static", "value": "s"}]}
            if name == "shaped":
                arguments["request_transform"] = {"version": 2, "template_engine": "Kriti", "method": TRANSFORM["method"],
                                                  "url": TRANSFORM["url"], "request_headers": {"add_headers": TRANSFORM["add_headers"]},
                                                  "body": {"action": "transform", "template": TRANSFORM["body"]}}
                entry["request_transform"] = TRANSFORM
            admin({"type": "pg_create_event_trigger", "args": arguments})
            declared.append(entry)
        metadata = {"version": 1, "tables": ["todo"], "event_triggers": declared}
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            (directory / "migrations").mkdir()
            (directory / "metadata").write_text(json.dumps(metadata))
            (directory / "targets").write_text(json.dumps({"main": {
                "host": "127.0.0.1", "port": int(environment["PG_GQL_DB_PORT"]), "user": "pggql", "database": "zig"}}))

            def run(*args, **more):
                done = subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=60,
                                      env=dict(environment, PGPASSWORD=environment["PG_GQL_DB_PASSWORD"], **more))
                assert done.returncode == 0, done.stdout + done.stderr[-2000:]

            cli = ROOT / "zig-out/bin/pg-gql"
            run(ROOT / "zig-out/bin/pg-gql-server", PG_GQL_EXPORT_SCHEMA_FILE=str(directory / "catalog"))
            run(cli, "event-triggers", directory / "metadata", directory / "catalog", directory / "migrations", "0001_events")
            run(cli, "migrate", ROOT / "test/fixtures/project.json", directory / "targets", directory / "migrations")
        for sql in WRITES:
            psql("hge", sql)
            psql("zig", sql)
        return metadata

    def settle():
        replay.wait(lambda: psql("hge", "SELECT count(*) FROM hdb_catalog.event_log WHERE NOT delivered AND NOT error") == "0"
                    and psql("zig", "SELECT count(*) FROM pggql_control.event WHERE status IN ('pending', 'sending')") == "0",
                    "delivery")

    def operator(path, body=None):
        request = urllib.request.Request(f"http://127.0.0.1:{management}{path}", data=None if body is None else json.dumps(body).encode(),
                                         headers={"x-hasura-admin-secret": state["secret"]})
        with urllib.request.urlopen(request, timeout=20) as response:
            return json.load(response)

    def outcomes():
        old = psql("hge", "SELECT trigger_name, CASE WHEN delivered THEN 'delivered' ELSE 'error' END, tries "
                          "FROM hdb_catalog.event_log ORDER BY trigger_name, payload->>'op', created_at")
        new = psql("zig", "SELECT trigger_name, status, tries FROM pggql_control.event ORDER BY trigger_name, op, sequence")
        return old.splitlines(), new.splitlines()

    post = replay.post

    def driven(url, body, headers, *args, **options):
        out = post(url, body, headers, *args, **options)
        # The last request of the case: both engines are up.
        if body.get("query") == DONE["query"] and "up" not in state and state.setdefault("asked", url) != url:
            state["up"] = True
            settle()
            state["first"] = outcomes()
            state["admin"]({"type": "pg_invoke_event_trigger", "args": {"source": "default", "name": "ok", "payload": {"a": [1, None]}}})
            invoked = operator("/events/invoke", {"trigger": "ok", "payload": {"a": [1, None]}})
            old_id = psql("hge", "SELECT id FROM hdb_catalog.event_log WHERE trigger_name = 'fail'")
            new_id = psql("zig", "SELECT id FROM pggql_control.event WHERE trigger_name = 'fail'")
            state["admin"]({"type": "pg_redeliver_event", "args": {"source": "default", "event_id": old_id}})
            assert operator(f"/events/{new_id}/redeliver", {}) == {"redelivering": True}
            settle()
            state["second"] = outcomes()
            state["fail_id"], state["invoked"] = new_id, invoked["event_id"]
            state["log"] = operator(f"/events/{new_id}")
            state["listed"] = operator("/events?trigger=fail&status=error&limit=5")
        return out

    replay.post = driven
    try:
        observed = replay.run_engines([DONE], None, SEED, lambda metadata, admin: None, prepare,
                                      server={"PG_GQL_MANAGEMENT_PORT": management})
    finally:
        replay.post = post
        server.shutdown()

    assert observed["done"]["match"], observed["done"]
    old = sorted(normal(r) for r in GOT if r[0] == "v2")
    new = sorted(normal(r) for r in GOT if r[0] == "zig")
    missing, extra = list(old), []
    for request in new:
        if request in missing:
            missing.remove(request)
        else:
            extra.append(request)
    assert not missing and not extra, "v2 only:\n%s\npg-gql only:\n%s" % ("\n".join(missing[:6]), "\n".join(extra[:6]))
    for stage in ("first", "second"):
        assert state[stage][0] == state[stage][1], (stage, state[stage])
    # One ID for every attempt at an event, and each send says it.
    ids = {}
    for engine, name, _, headers, body in GOT:
        if engine != "zig" or "event" not in body:
            continue
        assert headers["idempotency-key"] == body["id"] and headers["user-agent"] == "pg-gql", (headers, body)
        ids.setdefault((name, body["event"]["op"]), set()).add(body["id"])
    assert all(len(found) == 1 for found in ids.values()), ids
    assert ids[("ok", "MANUAL")] == {state["invoked"]} and ids[("fail", "INSERT")] == {state["fail_id"]}, ids
    log = state["log"]
    assert log["event"]["status"] == "error" and len(log["invocations"]) == 6, log
    assert [i["http_status"] for i in log["invocations"]] == [500] * 6 and log["invocations"][0]["response"] == '{"ok":true}', log
    assert [e["id"] for e in state["listed"]["events"]] == [state["fail_id"]], state["listed"]
    counts = {(c["trigger_name"], c["status"]): c["events"] for c in state["listed"]["counts"]}
    assert counts[("fail", "error")] == 1 and counts[("ok", "delivered")] == 2, counts
    print(f"ok: {len(new)} webhook calls as v2 made them, {len(state['second'][0])} events ending as v2's")


if __name__ == "__main__":
    main()
