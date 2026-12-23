"""Describe, plan, test, apply, export and revert through `pg-gql` (G2.05).

    zig build && python3 test/cli/cli_e2e.py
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
from replay import POSTGRES, docker, free_port, http_ok, port, wait  # noqa: E402
sys.path.insert(0, str(ROOT / "test"))
from bind import bind  # noqa: E402


def project(*columns):
    return {"version": 1, "tables": ["todo"], "roles": [{"name": "user", "select": [
        {"collection": "todo", "columns": list(columns),
         "predicate": {"user_id": {"_eq": {"session": "x-hasura-user-id"}}}}]}]}


def main():
    key = secrets.token_hex(32)
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        directory = Path(directory)
        db = docker("run", "-d", "-p", "127.0.0.1::5432", "--name", "pg-gql-cli-" + uuid.uuid4().hex,
                    "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + key, POSTGRES)
        scope.callback(docker, "rm", "-f", "-v", db)
        wait(lambda: subprocess.run(
            ["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]
        ).returncode == 0, "database startup")
        subprocess.run(["docker", "exec", "-i", db, "psql", "-q", "-v", "ON_ERROR_STOP=1", "-U", "pggql"],
                       input="CREATE TABLE todo (id integer PRIMARY KEY, user_id integer NOT NULL, title text, done boolean);",
                       text=True, check=True, timeout=60)
        bind("pggql", "127.0.0.1", port(db, 5432), "pggql", key)

        def write(name, value):
            path = directory / name
            path.write_text(json.dumps(value))
            return path

        first, second = write("first.json", project("id", "title")), write("second.json", project("id", "title", "done"))
        served = write("served.json", project("id", "title"))
        catalog = directory / "catalog.json"
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        base = dict(clean, PG_GQL_DB_PORT=port(db, 5432), PG_GQL_DB_PASSWORD=key, PG_GQL_ADMIN_SECRET=key,
                    PG_GQL_LISTEN_HOST="127.0.0.1")
        server = str(ROOT / "zig-out/bin/pg-gql-server")
        subprocess.run([server], env=dict(base, PG_GQL_EXPORT_SCHEMA_FILE=str(catalog)), check=True,
                       stderr=subprocess.DEVNULL, timeout=60)
        public, management = free_port(), free_port()
        process = subprocess.Popen(
            [server], env=dict(base, PG_GQL_METADATA_FILE=str(served), PG_GQL_LISTEN_PORT=public,
                               PG_GQL_MANAGEMENT_PORT=management),
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        scope.callback(process.wait, timeout=10)
        scope.callback(process.terminate)
        url = "http://127.0.0.1:" + management
        wait(lambda: process.poll() is None and http_ok("http://127.0.0.1:" + public + "/readyz"), "startup")

        def cli(*args, expect=0, secret=key):
            env = dict(clean) if secret is None else dict(clean, PG_GQL_ADMIN_SECRET=secret)
            done = subprocess.run([str(ROOT / "zig-out/bin/pg-gql"), *map(str, args)], env=env,
                                  capture_output=True, text=True, timeout=60)
            assert done.returncode == expect, (args, done.returncode, done.stdout, done.stderr)
            assert key not in done.stdout + done.stderr, args
            return json.loads(done.stdout) if done.stdout.strip() else None

        # describe: only what the role can see, one revision per listing.
        page = cli("describe", first, catalog, "--role", "user", "--limit", 1)
        roots = [root["name"] for root in page["roots"]]
        token = page["next"]
        while page["next"]:
            page = cli("describe", first, catalog, "--role", "user", "--limit", 1, "--after", page["next"])
            roots += [root["name"] for root in page["roots"]]
        assert roots == sorted(roots) and "todo" in roots and not [r for r in roots if r.startswith(("insert", "delete"))], roots
        operator = [root["name"] for root in cli("describe", first, catalog, "--limit", 100)["roots"]]
        assert "delete_todo" in operator, operator
        assert page["roots"][-1]["subscription"] and len(operator) == len(set(operator)), "a query is listed once, subscriptions with it"
        stale = cli("describe", second, catalog, "--role", "user", "--after", token, expect=2)
        assert stale == {"error": "StalePageToken"}, stale
        assert cli("describe", first, catalog, "--role", "nobody", expect=2) == {"error": "UnknownRole"}

        # plan: changed paths by name, and the roles they reach.
        plan = cli("plan", first, second, catalog)
        assert plan["paths"] == [{"path": "roles.user.select.todo.columns.done", "change": "added"}], plan
        assert plan["roles"] == [{"path": "user", "change": "changed"}], plan
        assert cli("plan", first, write("same.json", project("title", "id")), catalog)["paths"] == []

        # A new route shows its binding and who may call it.
        routed = dict(project("id", "title"), endpoints=[{
            "name": "todo", "method": "GET", "path": "/api/v1/todo/{id}",
            "query": "query($id: Int!) { todo_by_pk(id: $id) { title } }"}])
        route = cli("plan", first, write("routed.json", routed), catalog)["routes"]
        assert route == [{"name": "todo", "before": None,
                          "after": {"method": "GET", "path": "/api/v1/todo/{id}", "roles": ["user"]}}], route

        # test: what each role may and may not do, without a database.
        session = {"x-hasura-user-id": 1}
        cases = write("cases.json", [
            {"name": "reads done", "role": "user", "session": session, "query": "{ todo { done } }", "expect": "allowed"},
            {"name": "cannot delete", "role": "user", "session": session,
             "query": "mutation { delete_todo(where: {}) { affected_rows } }", "expect": "denied"},
            {"name": "needs identity", "role": "user", "query": "{ todo { id } }", "expect": "denied"},
        ])
        assert cli("test", second, catalog, cases)["failed"] == 0
        report = cli("test", first, catalog, cases, expect=2)
        assert [case["name"] for case in report["cases"] if not case["passed"]] == ["reads done"], report
        cli("test", second, catalog, write("none.json", []), expect=2)

        # A caller who gets the cases wrong is told what a case is, and each command can be asked for its own usage.
        refused = cli("test", second, catalog, write("wrong.json", {}), expect=1)
        assert refused["error"] == "InvalidCases" and refused["case"]["expect"] == "allowed | denied" and refused["cause"], refused
        for command, mentions in (("test", "cases.json is a list"), ("describe", "--role"), ("plan", "candidate")):
            done = subprocess.run([str(ROOT / "zig-out/bin/pg-gql"), command, "--help"], capture_output=True, text=True, timeout=30)
            lines = done.stdout.splitlines()
            assert done.returncode == 0 and lines[0].startswith(f"pg-gql {command} ") and mentions in done.stdout and len(lines) < 6, (command, done)
            assert subprocess.run([str(ROOT / "zig-out/bin/pg-gql"), "help", command], capture_output=True, text=True,
                                  timeout=30).stdout == done.stdout

        # apply, export and revert by revision.
        start = cli("status", url)
        assert start["drift"] == "none" and start["revision"] == cli("bundle", first, catalog)["bundle"], start
        def reads_done():
            request = urllib.request.Request(
                "http://127.0.0.1:" + public + "/v1/graphql", json.dumps({"query": "{ todo { done } }"}).encode(),
                {"content-type": "application/json", "x-hasura-admin-secret": key, "x-hasura-role": "user",
                 "x-hasura-user-id": "1"})
            try:
                with urllib.request.urlopen(request, timeout=10) as response:
                    return "data" in json.load(response)
            except urllib.error.HTTPError:
                return False

        assert not reads_done(), "the first revision must not grant the column"
        applied = cli("apply", url, second, "--expect", start["revision"])
        assert reads_done()
        assert applied["previous"] == start["revision"] and applied["revision"] == plan["to"], applied
        assert cli("apply", url, second, "--expect", start["revision"])["revision"] == plan["to"]
        lost = cli("apply", url, first, "--expect", "0" * 64, expect=2)
        assert lost["error"] == "RevisionConflict", lost
        assert json.loads(served.read_text()) == project("id", "title", "done")
        assert cli("export", url) == project("id", "title", "done")
        assert cli("export", url, start["revision"]) == project("id", "title")
        assert cli("revert", url, start["revision"], "--expect", plan["to"])["revision"] == start["revision"]
        assert cli("export", url) == project("id", "title")
        # The restored revision serves what it served before, not only its name.
        assert not reads_done()
        cli("revert", url, "f" * 64, "--expect", start["revision"], expect=2)

        # No browser manages revisions on this server, listed origin or not.
        def ask(address, method, origin, **headers):
            request = urllib.request.Request(address + "/revision", method=method, headers={"Origin": origin, **headers})
            try:
                with urllib.request.urlopen(request, timeout=10) as response:
                    return response.status, response.headers
            except urllib.error.HTTPError as error:
                with error:
                    return error.code, error.headers

        secret = {"x-hasura-admin-secret": key}
        assert ask(url, "GET", "http://localhost:5173", **secret)[0] == 401
        assert ask(url, "OPTIONS", "http://localhost:5173")[0] == 401

        # The console an operator names does, with the secret, from this machine only.
        local_public, local_management = free_port(), free_port()
        developer = subprocess.Popen(
            [server], env=dict(base, PG_GQL_METADATA_FILE=str(write("local.json", project("id"))),
                               PG_GQL_LISTEN_PORT=local_public, PG_GQL_MANAGEMENT_PORT=local_management,
                               PG_GQL_CONSOLE_ORIGIN="http://localhost:5173"),
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        scope.callback(developer.wait, timeout=10)
        scope.callback(developer.terminate)
        local = "http://127.0.0.1:" + local_management
        wait(lambda: developer.poll() is None and http_ok("http://127.0.0.1:" + local_public + "/readyz"), "console server")
        status, headers = ask(local, "OPTIONS", "http://localhost:5173")
        assert status == 204 and headers["access-control-allow-origin"] == "http://localhost:5173", (status, headers)
        assert "x-hasura-admin-secret" in headers["access-control-allow-headers"], headers
        status, headers = ask(local, "GET", "http://localhost:5173", **secret)
        assert status == 200 and headers["access-control-allow-origin"] == "http://localhost:5173", (status, headers)
        assert ask(local, "GET", "http://elsewhere.test", **secret)[0] == 403
        assert ask(local, "GET", "http://localhost:5173")[0] == 401
        assert ask(local, "GET", "http://localhost:5173", Host="rebound.test", **secret)[0] == 403
        exposed = subprocess.run(
            [server], env=dict(base, PG_GQL_METADATA_FILE=str(directory / "local.json"), PG_GQL_LISTEN_PORT=free_port(),
                               PG_GQL_MANAGEMENT_PORT=free_port(), PG_GQL_MANAGEMENT_HOST="0.0.0.0",
                               PG_GQL_CONSOLE_ORIGIN="http://localhost:5173"),
            capture_output=True, text=True, timeout=60)
        assert exposed.returncode != 0 and "ConsoleOriginRequiresLoopback" in exposed.stderr, exposed.stderr[:600]

        # Only the operator, only over a channel that keeps the secret.
        cli("apply", url, second, "--expect", start["revision"], expect=2, secret="wrong")
        cli("status", url, expect=1, secret=None)
        refused = cli("status", "http://db.example.com:9000", expect=1)
        assert refused == {"error": "PlainHttpToRemoteHost"}, refused
        for path in ("/revision/..%2F..%2Fserved.json", "/revision/../served.json", "/revision/" + "g" * 64):
            request = urllib.request.Request(url + path, headers={"x-hasura-admin-secret": key})
            try:
                urllib.request.urlopen(request, timeout=10)
                raise AssertionError("read outside the history: " + path)
            except urllib.error.HTTPError as error:
                assert error.code == 404, (path, error.code)
        assert cli("status", url)["revision"] == start["revision"]
    print("cli e2e passed")


if __name__ == "__main__":
    main()
