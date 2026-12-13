"""Read-only comparison on a disposable, synthetic album database. Run from pg-gql."""
import contextlib
import json
import os
import secrets
import socket
import subprocess
import time
import urllib.request
import uuid


def docker(*args):
    return subprocess.check_output(["docker", *args], text=True, timeout=60).strip()


def port(container, internal):
    return docker("port", container, str(internal) + "/tcp").split(":")[-1]


def ready(url, process=None):
    for _ in range(120):
        if process and process.poll() is not None:
            raise RuntimeError("server exited before startup")
        try:
            with urllib.request.urlopen(url, timeout=1) as response:
                if response.status == 200:
                    return
        except OSError:
            time.sleep(0.25)
    raise RuntimeError("startup timed out")


CASES = {
    "ordered": "{album(order_by:{album_id:asc},limit:2){album_id title}}",
    "relationship": "{album_by_pk(album_id:1){title artist{name}}}",
    "summary": "{album_aggregate{aggregate{count max{album_id}}}}",
    "aggregate shorthand": "{album_aggregate{count}}",
    "mutation schema": '{__type(name:"mutation_root"){fields{name}}}',
    "subscription schema": "{__schema{subscriptionType{name}}}",
    "invalid field": "{album{missing}}",
}


def main():
    key = secrets.token_hex(32)

    def post(url, body):
        request = urllib.request.Request(url, json.dumps(body).encode(), headers={
            "Content-Type": "application/json", "x-hasura-admin-secret": key})
        with urllib.request.urlopen(request, timeout=10) as response:
            return json.load(response)

    with contextlib.ExitStack() as scope:
        net = "pg-gql-review-" + uuid.uuid4().hex
        docker("network", "create", net)
        scope.callback(docker, "network", "rm", net)

        def start(*args):
            cid = docker("run", "--pull=never", "-d", "--network", net, *args)
            scope.callback(docker, "rm", "-f", "-v", cid)
            return cid

        db = start("--network-alias", "fixture", "-p", "127.0.0.1::5432",
                   "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + key, "postgres:16")
        for _ in range(60):
            if subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1",
                               "-U", "pggql"]).returncode == 0:
                break
            time.sleep(0.25)
        else:
            raise RuntimeError("database startup timed out")
        with open("test/fixtures/seed.sql", "rb") as sql:
            subprocess.run(["docker", "exec", "-i", db, "psql", "-v", "ON_ERROR_STOP=1",
                            "-U", "pggql"], stdin=sql, check=True)
        hge = start("-p", "127.0.0.1::8080", "-e", "HASURA_GRAPHQL_ENABLE_TELEMETRY=false",
                    "-e", "HASURA_GRAPHQL_ADMIN_SECRET=" + key, "-e",
                    f"HASURA_GRAPHQL_DATABASE_URL=postgres://pggql:{key}@fixture:5432/pggql",
                    "hasura/graphql-engine:v2.50.3")
        h = "http://127.0.0.1:" + port(hge, 8080)
        ready(h + "/healthz")
        for table in ("artist", "album"):
            post(h + "/v1/metadata", {"type": "pg_track_table", "args": {
                "source": "default", "table": {"schema": "public", "name": table}}})
        post(h + "/v1/metadata", {"type": "pg_create_object_relationship", "args": {
            "source": "default", "table": {"schema": "public", "name": "album"},
            "name": "artist", "using": {"foreign_key_constraint_on": "artist_id"}}})
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            local_port = str(sock.getsockname()[1])
        env = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        proc = subprocess.Popen(["./zig-out/bin/pg-gql-server"], env=dict(
            env, PG_GQL_DB_PORT=port(db, 5432), PG_GQL_DB_PASSWORD=key, PG_GQL_ADMIN_SECRET=key,
            PG_GQL_LISTEN_HOST="127.0.0.1", PG_GQL_LISTEN_PORT=local_port))
        scope.callback(proc.wait, timeout=5)
        scope.callback(proc.terminate)
        z = "http://127.0.0.1:" + local_port
        ready(z + "/readyz", proc)
        for label, query in CASES.items():
            a, b = [post(base + "/v1/graphql", {"query": query}) for base in (h, z)]
            if label == "mutation schema":
                a, b = [sorted(x["name"] for x in result["data"]["__type"]["fields"])
                        for result in (a, b)]
            print(json.dumps(dict(case=label, equal=a == b, hasura=a, zig=b)))


if __name__ == "__main__":
    main()
