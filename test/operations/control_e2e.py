"""Control APIs (G6.06): replacing the metadata is all or nothing and refuses a
stale writer, what the database lost is named, a reload takes up what it
gained, explain shows each caller's statement without running it, and a v2
management call is told what does that here.

    zig build && python3 test/operations/control_e2e.py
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

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test", "test/replay"):
    sys.path.insert(0, str(ROOT / directory))
from bind import bind  # noqa: E402
import replay  # noqa: E402

BIN = ROOT / "zig-out/bin"


def main():
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        password, secret = secrets.token_hex(16), secrets.token_hex(32)
        db = replay.docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                           "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(replay.docker, "rm", "-f", "-v", db)
        replay.wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]
                                           ).returncode == 0, "database startup")
        db_port = replay.port(db, 5432)
        command = ["docker", "exec", "-i", db, "psql", "-qAt", "-v", "ON_ERROR_STOP=1", "-U", "pggql", "-d"]

        def psql(sql):
            done = subprocess.run([*command, "app"], input=sql, capture_output=True, text=True, timeout=60)
            assert done.returncode == 0, (sql, done.stderr)
            return done.stdout.strip()

        replay.wait(lambda: subprocess.run([*command, "pggql", "-c", "CREATE DATABASE app"], capture_output=True).returncode == 0,
                    "database")
        psql("CREATE TABLE todo (id int PRIMARY KEY, title text NOT NULL, owner text NOT NULL); "
             "CREATE TABLE note (id int PRIMARY KEY); INSERT INTO todo VALUES (1, 'one', 'u1'), (2, 'two', 'u2')")
        bind("app", "127.0.0.1", db_port, "pggql", password)
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        environment = dict(clean, PG_GQL_DB_PORT=db_port, PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app",
                           PG_GQL_ADMIN_SECRET=secret, PG_GQL_LISTEN_HOST="127.0.0.1")
        declared = {"version": 1, "tables": ["todo"], "roles": [{"name": "user", "select": [{
            "collection": "todo", "columns": ["id", "title"],
            "predicate": {"owner": {"_eq": {"session": "x-hasura-user-id"}}}}]}]}
        metadata = directory / "metadata.json"
        metadata.write_text(json.dumps(declared))
        public, management = replay.free_port(), replay.free_port()
        log = open(directory / "server.log", "w+")
        scope.callback(log.close)
        process = subprocess.Popen([BIN / "pg-gql-server"], stdout=subprocess.DEVNULL, stderr=log, env=dict(
            environment, PG_GQL_METADATA_FILE=str(metadata), PG_GQL_LISTEN_PORT=public, PG_GQL_MANAGEMENT_PORT=management))
        scope.callback(process.wait, timeout=30)
        scope.callback(process.kill)
        replay.wait(lambda: process.poll() is None and replay.http_ok(f"http://127.0.0.1:{management}/healthz"), "server")

        def call(path, body=None, port=None, admin=True):
            headers = {"content-type": "application/json"}
            if admin:
                headers["x-hasura-admin-secret"] = secret
            request = urllib.request.Request(f"http://127.0.0.1:{port or management}{path}",
                                             data=None if body is None else json.dumps(body).encode(), headers=headers)
            try:
                with urllib.request.urlopen(request, timeout=20) as answer:
                    return answer.status, json.loads(answer.read())
            except urllib.error.HTTPError as refused:
                return refused.code, json.loads(refused.read())

        def cli(*args, fails=False):
            done = subprocess.run([str(BIN / "pg-gql"), *args], capture_output=True, text=True, timeout=60,
                                  env=dict(environment))
            assert (done.returncode != 0) == fails, (args, done.stdout, done.stderr[-800:])
            return json.loads(done.stdout)

        url = f"http://127.0.0.1:{management}"
        first = call("/revision")[1]["revision"]

        # A replacement with one bad entry changes nothing: there is no partial apply.
        partial = dict(declared, tables=["todo", "note", "absent"])
        status, refused = call("/revision", {"expected": first, "metadata": partial})
        assert status == 422 and refused["error"] == "UnknownTrackedTable", refused
        assert refused["message"] == "the database has no table 'absent'" and refused["path"] == "$.tables[2]", refused
        assert call("/revision")[1]["revision"] == first
        assert call("/v1/graphql", {"query": "{ note { id } }"}, port=public)[1].get("errors")
        # Two writers from the same revision: one wins.
        both = dict(declared, tables=["todo", "note"])
        status, applied = call("/revision", {"expected": first, "metadata": both})
        assert status == 200, applied
        second = applied["revision"]
        status, conflict = call("/revision", {"expected": first, "metadata": {"version": 1, "tables": ["note"]}})
        assert status == 409 and conflict == {"error": "RevisionConflict", "revision": second}, conflict

        # Explain: each caller's own statement, and nothing run.
        query = {"query": "query Q($n: Int) { todo(limit: $n) { id title } }", "variables": {"n": 5}}
        status, admin = call("/explain", query)
        assert status == 200 and admin["statements"][0]["field"] == "todo" and admin["statements"][0]["plan"][0]["Plan"], admin
        status, scoped = call("/explain", dict(query, session={"x-hasura-role": "user", "x-hasura-user-id": "u1"}))
        assert status == 200 and "owner" in scoped["statements"][0]["sql"] and "owner" not in admin["statements"][0]["sql"], scoped
        assert "Actual" not in json.dumps(scoped), "explain ran the statement"
        for body, error in (({"query": "{ todo { owner } }", "session": {"x-hasura-role": "user", "x-hasura-user-id": "u1"}}, None),
                            ({"query": "{ todo { id } }", "session": {"x-hasura-role": "nobody"}}, "UnknownRole"),
                            ({"query": "{ todo { id } }", "session": {}}, "RoleRequired"),
                            ({"query": "mutation { delete_todo(where: {}) { affected_rows } }"}, None)):
            status, answer = call("/explain", body)
            assert status == 422 and (error or "") in answer["error"], (body, status, answer)
        assert psql("SELECT count(*) FROM todo") == "2"
        assert call("/explain", query, admin=False)[0] == 401
        assert call("/explain", query, port=public)[0] == 404
        request_file = directory / "explain.json"
        request_file.write_text(json.dumps(query))
        assert cli("explain", url, str(request_file))["statements"]

        # Inconsistencies: what the database lost, by name.
        assert call("/inconsistencies") == (200, {"consistent": True, "error": None, "message": None, "path": None, "missing": []})
        psql("ALTER TABLE todo DROP COLUMN title; DROP TABLE note")
        found = cli("inconsistencies", url)
        assert not found["consistent"] and found["error"] == "UnknownTrackedTable" and "'note'" in found["message"], found
        assert sorted((m["type"], m["name"]) for m in found["missing"]) == [
            ("column", "public.todo.title"), ("table", "public.note")], found
        # Reloading what no longer compiles is refused and keeps what is served.
        assert call("/revision", {"expected": second})[0] == 422 and call("/revision")[1]["revision"] == second
        psql("ALTER TABLE todo ADD COLUMN title text NOT NULL DEFAULT ''; CREATE TABLE note (id int PRIMARY KEY)")
        assert call("/inconsistencies")[1]["consistent"]

        # A reload takes up a new column without the metadata being sent again.
        psql("ALTER TABLE note ADD COLUMN body text")
        assert call("/v1/graphql", {"query": "{ note { body } }"}, port=public)[1].get("errors")
        reloaded = cli("reload", url, "--expect", second)
        assert reloaded["revision"] != second
        assert call("/v1/graphql", {"query": "{ note { body } }"}, port=public)[1] == {"data": {"note": []}}
        # Repeating it, as after a lost answer, finds it already done.
        assert cli("reload", url, "--expect", second)["revision"] == reloaded["revision"]

        # One part at a time, found by name; all of a request or none of it.
        now = reloaded["revision"]
        grant = {"collection": "note", "columns": ["id"]}
        edits = directory / "changes.json"

        def change(changes, *options, expected, fails=False):
            edits.write_text(json.dumps(changes))
            return cli("change", url, str(edits), "--expect", expected, *options, fails=fails)

        def notes(columns="id"):
            return call("/explain", {"query": "{ note { %s } }" % columns, "session": {"x-hasura-role": "user", "x-hasura-user-id": "u1"}})[0]

        assert notes() == 422
        wanted = [{"set": ["roles", "user", "select", "note"], "value": grant}]
        tried = change(wanted, "--check", expected=now)
        assert tried["roles"] == [{"path": "user", "change": "changed"}] and tried["breaking"] == [], tried
        assert call("/revision")[1]["revision"] == now and notes() == 422, "a check changed something"
        made = change(wanted, expected=now)
        assert made["revision"] == tried["revision"] and made["previous"] == now and notes() == 200, made
        assert json.loads(metadata.read_text())["roles"][0]["select"][1] == grant
        # As after a lost answer: made already, and said so.
        assert change(wanted, expected=now)["revision"] == made["revision"]
        # Another change made to the old revision would undo this one.
        lost = change([{"remove": ["roles", "user", "select", "todo", "predicate"]}], expected=now, fails=True)
        assert lost == {"error": "RevisionConflict", "revision": made["revision"]}, lost
        assert change(wanted, "--check", expected=now, fails=True)["error"] == "RevisionConflict"
        assert change(wanted, expected="0" * 64, fails=True)["error"] == "RevisionConflict"
        now = made["revision"]
        # A path that is not there is named, and what came before it is not kept.
        for changes, error in (([{"set": ["roles", "user", "select", "note", "columns"], "value": ["id", "body"]},
                                 {"remove": ["actions", "pay"]}], {"error": "UnknownPath", "change": 1}),
                               ([{"set": ["roles", "nobody", "select"], "value": []}], {"error": "UnknownPath", "change": 0}),
                               ([{"set": ["tables", "note"], "value": "todo"}], {"error": "InvalidChange", "change": 0}),
                               # A table that a role still reads.
                               ([{"remove": ["tables", "note"]}], None)):
            refused = change(changes, expected=now, fails=True)
            assert refused == error if error else "change" not in refused, (changes, refused)
        assert call("/revision")[1]["revision"] == now and notes() == 200 and notes("body") == 422
        both = call("/revision", {"expected": now, "metadata": declared, "changes": []})
        assert both[0] == 400, both
        assert cli("show", url, "roles", "user", "select", "note") == grant
        assert cli("show", str(metadata), "tables") == ["todo", "note"]
        assert cli("show", url, "roles", "other", fails=True) == {"error": "UnknownPath"}
        edits.write_text(json.dumps([{"remove": ["roles", "user", "select", "note"]}, {"remove": ["tables", "note"]}]))
        assert [grant["collection"] for grant in cli("edit", str(metadata), str(edits))["roles"][0]["select"]] == ["todo"]
        assert cli("change", url, str(edits), "--expect", now)["previous"] == now and notes() == 422
        assert call("/revision/check", {"expected": now}, admin=False)[0] == 401
        assert call("/revision/check")[0] == 405
        # A check is not recorded as an activation.
        paths = [entry["path"] for entry in call("/audit")[1]]
        assert "/revision/check" in paths and "/revision" in paths, paths

        # A v2 management call is told what does it here, on both listeners.
        for path in ("/v1/metadata", "/v1/query", "/v2/query", "/v1/graphql/explain", "/v1/version", "/v1alpha1/config"):
            for port in (public, management):
                status, answer = call(path, {"type": "bulk", "args": []}, port=port)
                assert status == 404 and answer["error"] == "not supported" and answer["use"], (path, answer)
        assert call("/v1/elsewhere", {}, port=public)[1] == {"error": "not found"}
    print("control APIs passed: atomic replace, changes by name, checks, conflicts, reload, inconsistencies, explain and legacy calls")


if __name__ == "__main__":
    main()
