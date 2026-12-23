"""`deploy/kubernetes.yaml` on a real, single-node cluster, changed only where it
says "set": both replicas become ready over verified TLS and serve the metadata
given, a rollout and an eviction lose no request, and a database outage takes
the pods out of service without restarting them.

    docker build -t pg-gql . && python3 test/operations/kubernetes_e2e.py pg-gql

Given a second image, of another version, it starts with that one, upgrades to the
first under load, goes back, and upgrades again: no request fails and every write
that was answered is there.

The cluster is k3s in one privileged container, removed at the end.
"""
import collections
import contextlib
import itertools
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import threading
import time
import uuid

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
import replay  # noqa: E402
from replay import docker  # noqa: E402

K3S = os.environ.get("PGGQL_TEST_K3S") or "rancher/k3s:v1.32.9-k3s1@sha256:af1f66e58580ea4027eeef9a65ef95cc29554ff96c8eddb4fc1267c71fe15328"
# What the cluster itself runs, given to it: it need not reach a registry.
OWN = {"rancher/mirrored-pause:3.6": "sha256:74c4244427b7312c5b901fe0f67cbc53683d06f4f24c6faee65d4182bf0fa893",
       "rancher/mirrored-coredns-coredns:1.12.3": "sha256:1391544c978029fcddc65068f6ad67f396e55585b664ecccd7fefba029b9b706"}
DATABASE = "database.default.svc"
NODE_PORT = 30080
NUMBERS = itertools.count(1)


@contextlib.contextmanager
def traffic(url, headers):
    """Asks and writes all the time, on a new connection each time, and counts the
    answers. `seen.written` holds the rows that were answered for."""
    seen, stop = collections.Counter(), threading.Event()
    seen.written = []

    def write():
        while not stop.is_set():
            id = next(NUMBERS)
            try:
                answer = replay.post(url, {"query": "mutation($id: Int!) { insert_kept_one(object: {id: $id}) { id } }", "variables": {"id": id}}, headers)
                good = answer["body"] == {"data": {"insert_kept_one": {"id": id}}}
                seen["ok" if good else str(answer)] += 1
                if good:
                    seen.written.append(id)
            except OSError as error:
                seen[repr(error)] += 1
            time.sleep(0.01)

    def ask():
        while not stop.is_set():
            try:
                answer = replay.post(url, {"query": "{ todo { title } }"}, headers)
                good = answer["body"] == {"data": {"todo": [{"title": "one"}]}}
                seen["ok" if good else str(answer)] += 1
            except OSError as error:
                seen[repr(error)] += 1
            time.sleep(0.01)

    threads = [threading.Thread(target=ask) for _ in range(4)] + [threading.Thread(target=write)]
    for thread in threads:
        thread.start()
    try:
        yield seen
    finally:
        stop.set()
        for thread in threads:
            thread.join()


def main(image, other=None):
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        password, secret = secrets.token_hex(16), secrets.token_hex(32)
        work = Path(temporary)
        work.chmod(0o755)
        network = "pg-gql-kubernetes-" + uuid.uuid4().hex
        docker("network", "create", network)
        scope.callback(docker, "network", "rm", network)

        def start(*args):
            container = docker("run", "-d", "--network", network, *args)
            scope.callback(docker, "rm", "-f", "-v", container)
            return container

        subprocess.run([ROOT / "test/tls/gen-certs.sh", work / "certs", DATABASE], check=True, capture_output=True)
        db = start("-v", f"{work}/certs:/certs:ro", "-e", "POSTGRES_PASSWORD=" + secrets.token_hex(16),
                   "--entrypoint", "bash", replay.POSTGRES, "-c",
                   "install -o postgres -m 0600 /certs/server.key /tmp/server.key && exec docker-entrypoint.sh postgres "
                   "-c ssl=on -c ssl_cert_file=/certs/server.crt -c ssl_key_file=/tmp/server.key")
        node = start("--privileged", "--tmpfs", "/run", "--tmpfs", "/var/run", "-p", f"127.0.0.1::{NODE_PORT}", K3S,
                     "server", "--disable=traefik,metrics-server,servicelb,local-storage", "--snapshotter=native")

        def kubectl(*args, **kwargs):
            done = subprocess.run(["docker", "exec", "-i", node, "kubectl", *args], capture_output=True, text=True, timeout=300, **kwargs)
            assert done.returncode == 0, (args, done.stdout, done.stderr)
            return done.stdout.strip()

        def apply(*objects):
            kubectl("apply", "-f", "-", input=json.dumps({"apiVersion": "v1", "kind": "List", "items": objects}))

        def named(kind, name, **rest):
            return {"apiVersion": "v1", "kind": kind, "metadata": {"name": name}, **rest}

        replay.wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1"]).returncode == 0, "database startup")
        # A shared machine may take minutes over a cluster.
        up = lambda: subprocess.run(["docker", "exec", node, "kubectl", "get", "serviceaccount", "default"], capture_output=True).returncode == 0
        ends = time.monotonic() + 240
        while not up():
            if time.monotonic() > ends:
                log = subprocess.run(["docker", "logs", "--tail", "60", node], capture_output=True, text=True)
                raise AssertionError("no cluster after 240 s\n" + log.stdout + log.stderr)
            time.sleep(1)
        address = docker("inspect", "-f", "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}", db)
        # As the manifest says: set up and migrated by a role that may change the
        # schema, then served by one that owns nothing.
        owner = secrets.token_hex(16)
        subprocess.run(["docker", "exec", "-i", db, "psql", "-q", "-U", "postgres", "-v", "ON_ERROR_STOP=1"], check=True, text=True, input=f"""
            CREATE ROLE app_owner LOGIN PASSWORD '{owner}'; CREATE ROLE app_api LOGIN PASSWORD '{password}';
            CREATE DATABASE app OWNER app_owner;""")
        project = work / "project"
        (project / "migrations").mkdir(parents=True)
        (project / "migrations/0001_todo.sql").write_text(
            "CREATE TABLE todo (id int PRIMARY KEY, title text NOT NULL); INSERT INTO todo VALUES (1, 'one');"
            "CREATE TABLE hidden (id int PRIMARY KEY); GRANT SELECT ON todo TO app_api;"
            "CREATE TABLE kept (id int PRIMARY KEY); GRANT SELECT, INSERT ON kept TO app_api;")
        (project / "project.json").write_text(json.dumps({
            "project": "app", "isolation": "database", "tenants": [{"id": "main", "target": "main", "epoch": 1}]}))
        (project / "targets.json").write_text(json.dumps({"main": {
            "host": DATABASE, "port": 5432, "user": "app_owner", "database": "app", "sslmode": "verify-full", "sslrootcert": "/certs/ca.crt"}}))
        for command in (["setup"], ["migrate", "/project/migrations"]):
            docker("run", "--rm", "--network", network, "--add-host", f"{DATABASE}:{address}", "-v", f"{project}:/project:ro",
                   "-v", f"{work}/certs/ca.crt:/certs/ca.crt:ro", "-e", "PGPASSWORD=" + owner, "--entrypoint", "pg-gql", image,
                   command[0], "/project/project.json", "/project/targets.json", *command[1:])
        image_file = work / "image.tar"
        docker("tag", image, "docker.io/library/pg-gql:e2e")
        scope.callback(docker, "rmi", "docker.io/library/pg-gql:e2e")
        for name, digest in OWN.items():
            docker("pull", "-q", f"{name}@{digest}")
            docker("tag", f"{name}@{digest}", name)
        tags = ["docker.io/library/pg-gql:e2e"]
        if other:
            tags.append("docker.io/library/pg-gql:other")
            docker("tag", other, tags[1])
            scope.callback(docker, "rmi", tags[1])
        docker("save", "-o", str(image_file), *tags, *OWN)
        with image_file.open("rb") as file:
            subprocess.run(["docker", "exec", "-i", node, "ctr", "-n", "k8s.io", "images", "import", "-"], stdin=file, check=True,
                           capture_output=True, timeout=300)

        apply(named("Service", "database", spec={"clusterIP": "None", "ports": [{"port": 5432}]}),
              named("Endpoints", "database", subsets=[{"addresses": [{"ip": address}], "ports": [{"port": 5432}]}]),
              named("Secret", "pg-gql", stringData={
                  "pgpass": f"{DATABASE}:5432:app:app_api:{password}\n", "admin-secret": secret,
                  "ca.crt": (work / "certs/ca.crt").read_text()}),
              named("ConfigMap", "pg-gql", data={"metadata.json": json.dumps({"version": 1, "tables": ["todo", "kept"], "roles": []})}),
              # Traffic from outside, balanced as the manifest's own Service is.
              named("Service", "outside", spec={"type": "NodePort", "selector": {"app": "pg-gql"},
                                                "ports": [{"port": 80, "targetPort": "http", "nodePort": NODE_PORT}]}))
        manifest = (ROOT / "deploy/kubernetes.yaml").read_text()
        for given, chosen in (("image: REGISTRY/pg-gql", f"image: {tags[-1]}"), ("value: db.example.internal", f"value: {DATABASE}")):
            assert given in manifest, given
            manifest = manifest.replace(given, chosen)
        kubectl("apply", "-f", "-", input=manifest)

        def pods():
            found = json.loads(kubectl("get", "pods", "-l", "app=pg-gql", "-o", "json"))["items"]
            return [pod for pod in found if "deletionTimestamp" not in pod["metadata"]]

        def ready(pod):
            return any(c["type"] == "Ready" and c["status"] == "True" for c in pod["status"].get("conditions", []))

        def rolled_out():
            try:
                kubectl("rollout", "status", "deployment/pg-gql", "--timeout=120s")
            except AssertionError as error:
                for what in (["get", "pods", "-A", "-o", "wide"], ["get", "events", "-A"], ["logs", "-l", "app=pg-gql", "-c", "pg-gql", "--prefix"]):
                    shown = subprocess.run(["docker", "exec", node, "kubectl", *what], capture_output=True, text=True)
                    print(shown.stdout + shown.stderr, file=sys.stderr)
                raise error

        rolled_out()
        assert [ready(pod) for pod in pods()] == [True, True], pods()
        url, admin = f"http://127.0.0.1:{replay.port(node, NODE_PORT)}/v1/graphql", {"x-hasura-admin-secret": secret}
        replay.wait(lambda: replay.http_ok(url.replace("/v1/graphql", "/readyz")), "the Service")
        # The metadata decides what is served, not what the database holds.
        assert "errors" in replay.post(url, {"query": "{ hidden { id } }"}, admin)["body"]
        # Operators reach the other Service, from inside.
        metrics = docker("exec", node, "wget", "-qO-", "http://" + kubectl(
            "get", "service", "pg-gql-management", "-o", "jsonpath={.spec.clusterIP}") + ":8081/healthz")
        assert "ok" in metrics, metrics

        def versions():
            return {json.loads(kubectl("exec", pod["metadata"]["name"], "-c", "pg-gql", "--", "pg-gql", "version"))["version"] for pod in pods()}

        def roll(*command):
            """Replaces every pod under load. No request may fail, and no write be lost."""
            with traffic(url, admin) as seen:
                time.sleep(1)
                before = {pod["metadata"]["name"] for pod in pods()}
                kubectl(*command)
                rolled_out()
                replay.wait(lambda: len(pods()) == 2 and not before & {pod["metadata"]["name"] for pod in pods()}, "new pods")
                time.sleep(6)  # the old ones pause before they stop
            assert set(seen) == {"ok"} and seen["ok"] > 200, seen
            kept = docker("exec", db, "psql", "-U", "postgres", "-d", "app", "-Atc", "SELECT id FROM kept")
            assert set(seen.written) and set(seen.written) <= set(map(int, kept.split())), "a write was answered and is not there"
            print(f"{' '.join(command[:2])}: {seen['ok']} requests, {len(seen.written)} of them writes, none failed; version {versions()}")

        if other:
            upgrade = ["set", "image", "deployment/pg-gql", f"pg-gql={tags[0]}", f"passfile={tags[0]}"]
            old = versions()
            roll(*upgrade)
            new = versions()
            assert len(old) == len(new) == 1 and old != new, (old, new)
            roll("rollout", "undo", "deployment/pg-gql")
            assert versions() == old
            roll(*upgrade)
            assert versions() == new
        roll("rollout", "restart", "deployment/pg-gql")

        # A node being drained: one pod may go, and the second not before it is replaced.
        def evict(name):
            return subprocess.run(["docker", "exec", "-i", node, "kubectl", "create", "--raw", f"/api/v1/namespaces/default/pods/{name}/eviction",
                                   "-f", "-"], input=json.dumps({"apiVersion": "policy/v1", "kind": "Eviction", "metadata": {"name": name}}),
                                  capture_output=True, text=True)

        with traffic(url, admin) as seen:
            first, second = (pod["metadata"]["name"] for pod in pods())
            assert evict(first).returncode == 0
            refused = evict(second)
            assert "disruption budget" in refused.stderr, refused
            replay.wait(lambda: len(pods()) == 2 and all(map(ready, pods())), "the replacement")
            time.sleep(6)
        assert set(seen) == {"ok"} and seen["ok"] > 200, seen

        # Without the database nothing is routed here, and nothing restarts.
        docker("pause", db)
        try:
            replay.wait(lambda: not any(map(ready, pods())), "pods out of service")
            time.sleep(35)  # over the liveness probe's three tries
        finally:
            docker("unpause", db)
        replay.wait(lambda: all(map(ready, pods())), "pods back in service")
        restarts = [status["restartCount"] for pod in pods() for status in pod["status"]["containerStatuses"]]
        assert restarts == [0, 0], restarts
        replay.wait(lambda: replay.http_ok(url.replace("/v1/graphql", "/readyz")), "the Service again")
        assert replay.post(url, {"query": "{ todo { title } }"}, admin)["status"] == 200
    print("Kubernetes manifest passed: TLS, rollout, eviction and database outage")


if __name__ == "__main__":
    main(*sys.argv[1:])
