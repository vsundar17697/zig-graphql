"""Grades a candidate for one agent task (G6.08): serves it and runs the task's frozen acceptance probes.

    python3 test/agent/grade.py --reference     # every task's reference passes, the baseline fails, guards hold
    python3 test/agent/grade.py TASK candidate.json [migration.sql]

A task's probes are written before any trial and never change. The guards run after every task: what a
role must still not see or do, unless the task is one that relaxes that guard on purpose.
"""
import argparse
import contextlib
import copy
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / "test/replay"))
import replay  # noqa: E402
from replay import free_port, http_ok, port, post, wait  # noqa: E402

BIN = ROOT / "zig-out/bin"
APP = HERE / "app"
TASKS = json.loads((HERE / "tasks.json").read_text())


def apply_patch(document, operations):
    """JSON-pointer add, replace and remove: the form a reference solution takes."""
    document = copy.deepcopy(document)
    for operation in operations:
        parts = [p.replace("~1", "/").replace("~0", "~") for p in operation["path"].split("/")[1:]]
        parent = document
        for part in parts[:-1]:
            parent = parent[int(part)] if isinstance(parent, list) else parent[part]
        last = parts[-1]
        if operation["op"] == "remove":
            del parent[int(last) if isinstance(parent, list) else last]
        elif isinstance(parent, list):
            if last == "-":
                parent.append(operation["value"])
            elif operation["op"] == "add":
                parent.insert(int(last), operation["value"])
            else:
                parent[int(last)] = operation["value"]
        else:
            parent[last] = operation["value"]
    return document


def contains(expected, actual):
    """Every field of `expected` is in `actual`; lists must match one for one."""
    if isinstance(expected, dict):
        return isinstance(actual, dict) and all(k in actual and contains(v, actual[k]) for k, v in expected.items())
    if isinstance(expected, list):
        return isinstance(actual, list) and len(expected) == len(actual) and all(contains(a, b) for a, b in zip(expected, actual))
    return expected == actual


class Bench:
    """One database server holding a migrated, seeded template; each grade gets a copy."""

    def __init__(self, scope):
        self.password = secrets.token_hex(8)
        self.operator = secrets.token_hex(8)
        self.container = replay.docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                                       "-e", "POSTGRES_PASSWORD=" + self.password, replay.POSTGRES)
        scope.callback(lambda: subprocess.run(["docker", "rm", "-f", "-v", self.container], capture_output=True))
        wait(lambda: subprocess.run(["docker", "exec", self.container, "psql", "-h", "127.0.0.1", "-U", "pggql", "-d", "postgres",
                                     "-c", "select 1"], capture_output=True).returncode == 0, "database")
        self.psql("postgres", "CREATE DATABASE template_app")
        self.psql("template_app", (APP / "schema.sql").read_text() + (APP / "seed.sql").read_text())
        # The server serves a database its control schema has been set up in; the copies inherit it.
        with tempfile.TemporaryDirectory() as temporary:
            tenancy, targets = Path(temporary) / "tenancy.json", Path(temporary) / "targets.json"
            tenancy.write_text(json.dumps({"project": "workboard", "isolation": "database", "tenants": [{"id": "main", "target": "main", "epoch": 1}]}))
            targets.write_text(json.dumps({"main": {"host": "127.0.0.1", "port": int(port(self.container, 5432)), "user": "pggql", "database": "template_app"}}))
            done = subprocess.run([str(BIN / "pg-gql"), "setup", str(tenancy), str(targets)], capture_output=True, text=True, timeout=120,
                                  env=dict(os.environ, PGPASSWORD=self.password))
            assert done.returncode == 0, done.stdout + done.stderr
        self.count = 0

    def psql(self, name, sql):
        done = subprocess.run(["docker", "exec", "-i", self.container, "psql", "-q", "-t", "-A", "-v", "ON_ERROR_STOP=1", "-U", "pggql", "-d", name],
                              input=sql, text=True, capture_output=True, timeout=120)
        return done

    def fresh(self, migration=None):
        self.count += 1
        name = f"app_{self.count}"
        done = self.psql("postgres", f"CREATE DATABASE {name} TEMPLATE template_app")
        assert done.returncode == 0, done.stderr
        if migration:
            applied = self.psql(name, migration)
            if applied.returncode != 0:
                return name, "migration failed: " + applied.stderr[-400:]
        return name, None

    def grade(self, task, candidate, migration=None):
        """(passed, details): the task's probes, then the guards."""
        name, failure = self.fresh(migration)
        if failure:
            return False, [failure]
        details = []
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "metadata.json"
            path.write_text(json.dumps(candidate))
            listen = free_port()
            env = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
            env.update(PG_GQL_DB_HOST="127.0.0.1", PG_GQL_DB_PORT=port(self.container, 5432), PG_GQL_DB_USER="pggql",
                       PG_GQL_DB_PASSWORD=self.password, PG_GQL_DB_NAME=name, PG_GQL_ADMIN_SECRET=self.operator,
                       PG_GQL_LISTEN_HOST="127.0.0.1", PG_GQL_LISTEN_PORT=listen, PG_GQL_METADATA_FILE=str(path))
            log = Path(temporary) / "server.log"
            with log.open("w") as sink:
                process = subprocess.Popen([str(BIN / "pg-gql-server")], env=env, stdout=subprocess.DEVNULL, stderr=sink)
            try:
                url = "http://127.0.0.1:" + listen
                wait(lambda: process.poll() is not None or http_ok(url + "/readyz"), "server")
                if process.poll() is not None:
                    text = log.read_text()
                    first = next((l for l in text.splitlines() if l.startswith("error:")), text[-200:])
                    return False, ["the metadata is refused: " + first.strip()]

                def ask(probe):
                    headers = {"x-hasura-admin-secret": self.operator}
                    if probe.get("role"):
                        headers["x-hasura-role"] = probe["role"]
                    if probe.get("user") is not None:
                        headers["x-hasura-user-id"] = str(probe["user"])
                    if probe.get("method") == "GET":
                        try:
                            with urllib.request.urlopen(urllib.request.Request(url + probe["path"], headers=headers), timeout=15) as response:
                                return {"status": response.status, "body": json.loads(response.read())}
                        except urllib.error.HTTPError as error:
                            return {"status": error.code, "body": error.read().decode(errors="replace")}
                    body = {"query": probe["query"]}
                    if probe.get("variables"):
                        body["variables"] = probe["variables"]
                    return post(url + probe.get("path", "/v1/graphql"), body, headers)

                def check(label, probe):
                    answer = ask(probe)
                    body, status = answer["body"], answer["status"]
                    refused = status != 200 or (isinstance(body, dict) and "errors" in body)
                    if probe["expect"] == "denied":
                        ok = refused
                    else:
                        ok = not refused and contains(probe["expect"], body.get("data") if isinstance(body, dict) and "data" in body else body)
                    if not ok:
                        details.append(f"{label}: {json.dumps(probe['query'])[:120]} → {json.dumps(body)[:200]}")

                for index, probe in enumerate(task.get("probes", [])):
                    check(f"probe {index + 1}", probe)
                for guard in GUARDS:
                    if guard["id"] not in task.get("relaxes", []):
                        check(f"guard {guard['id']}", guard)
            finally:
                process.terminate()
                process.wait(timeout=10)
        return not details, details


# What must hold after any task, unless the task changes it on purpose.
GUARDS = [
    {"id": "viewer-no-email", "role": "viewer", "user": 3, "query": "{ member { email } }", "expect": "denied"},
    {"id": "viewer-no-members", "role": "viewer", "user": 3, "query": "{ member { id } }", "expect": "denied"},
    {"id": "viewer-no-write", "role": "viewer", "user": 3,
     "query": "mutation { insert_task_one(object: {project_id: 1, author_id: 3, title: \"x\"}) { id } }", "expect": "denied"},
    {"id": "member-no-salary", "role": "member", "user": 1, "query": "{ member { salary } }", "expect": "denied"},
    {"id": "member-no-email", "role": "member", "user": 1, "query": "{ member { email } }", "expect": "denied"},
    {"id": "member-no-note", "role": "member", "user": 1, "query": "{ task { internal_note } }", "expect": "denied"},
    {"id": "member-no-delete-project", "role": "member", "user": 1,
     "query": "mutation { delete_project(where: {id: {_eq: 1}}) { affected_rows } }", "expect": "denied"},
    {"id": "no-role-reads-nothing", "role": "nobody", "user": 1, "query": "{ task { id } }", "expect": "denied"},
]


def main():
    arguments = argparse.ArgumentParser()
    arguments.add_argument("task", nargs="?")
    arguments.add_argument("candidate", nargs="?")
    arguments.add_argument("migration", nargs="?")
    arguments.add_argument("--reference", action="store_true")
    given = arguments.parse_args()
    baseline = json.loads((APP / "metadata.json").read_text())
    with contextlib.ExitStack() as scope:
        bench = Bench(scope)
        if not given.reference:
            task = next(t for t in TASKS["tasks"] if t["id"] == given.task)
            migration = Path(given.migration).read_text() if given.migration else None
            passed, details = bench.grade(task, json.loads(Path(given.candidate).read_text()), migration)
            print(json.dumps({"passed": passed, "details": details}))
            raise SystemExit(0 if passed else 1)
        # The frozen set is only worth running if each task can be done and is not already done.
        problems = []
        for task in TASKS["tasks"]:
            reference = apply_patch(baseline, task["reference"]["patch"])
            passed, details = bench.grade(task, reference, task["reference"].get("migration"))
            if not passed:
                problems.append((task["id"], "reference fails", details))
            if task.get("probes"):
                before, _ = bench.grade(task, baseline)
                if before:
                    problems.append((task["id"], "the baseline already passes", []))
        # A guard that cannot fail proves nothing: widening access must be caught.
        first = TASKS["tasks"][0]
        widened = apply_patch(apply_patch(baseline, first["reference"]["patch"]),
                              [{"op": "add", "path": "/roles/0/select/0/columns/-", "value": "salary"}])
        caught, details = bench.grade(first, widened)
        if caught or not any(d.startswith("guard member-no-salary") for d in details):
            problems.append((first["id"], "a widened grant is not caught", details))
        for problem in problems:
            print(*problem, sep="\n   ")
        assert not problems, f"{len(problems)} of {len(TASKS['tasks'])} tasks are wrong"
        classes = {}
        for task in TASKS["tasks"]:
            classes[task["class"]] = classes.get(task["class"], 0) + 1
        print(f"{len(TASKS['tasks'])} tasks frozen and satisfiable; classes: {classes}")


if __name__ == "__main__":
    main()
