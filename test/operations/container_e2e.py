"""The container image, run as `deploy/kubernetes.yaml` runs it: no root, no
capabilities, a read-only disk, and the password in a file made from a mounted
one. It sets up a database, migrates it, serves over verified TLS, reports its
health, survives losing the database and stops cleanly.

    docker build -t pg-gql . && python3 test/operations/container_e2e.py pg-gql
"""
import contextlib
import json
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
import replay  # noqa: E402
from replay import docker  # noqa: E402


def main(image):
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        password, secret = secrets.token_hex(16), secrets.token_hex(32)
        work = Path(temporary)
        work.chmod(0o755)

        def start(*args):
            container = docker("run", "-d", *args)
            scope.callback(docker, "rm", "-f", "-v", container)
            return container

        # The certificate names localhost, so both share the database's network.
        subprocess.run([ROOT / "test/tls/gen-certs.sh", work / "certs"], check=True, capture_output=True)
        db = start("-p", f"127.0.0.1:{replay.free_port()}:8080", "-v", f"{work}/certs:/certs:ro",
                   "-e", "POSTGRES_PASSWORD=" + password, "--entrypoint", "bash", replay.POSTGRES, "-c",
                   "install -o postgres -m 0600 /certs/server.key /tmp/server.key && exec docker-entrypoint.sh postgres "
                   "-c ssl=on -c ssl_cert_file=/certs/server.crt -c ssl_key_file=/tmp/server.key")
        ready = lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1"]).returncode == 0
        replay.wait(ready, "database startup")
        public = f"http://127.0.0.1:{replay.port(db, 8080)}"

        project, mounted = work / "project", work / "secret"
        (project / "migrations").mkdir(parents=True)
        mounted.mkdir()
        (project / "migrations/0001_todo.sql").write_text(
            "CREATE TABLE todo (id int PRIMARY KEY, title text NOT NULL); INSERT INTO todo VALUES (1, 'one');")
        (project / "project.json").write_text(json.dumps({
            "project": "image", "isolation": "database", "tenants": [{"id": "main", "target": "main", "epoch": 1}]}))
        (project / "targets.json").write_text(json.dumps({"main": {
            "host": "localhost", "port": 5432, "user": "postgres", "database": "postgres",
            "sslmode": "verify-full", "sslrootcert": "/secret/ca.crt"}}))
        (mounted / "ca.crt").write_bytes((work / "certs/ca.crt").read_bytes())
        (mounted / "pgpass").write_text(f"localhost:5432:postgres:postgres:{password}\n")
        locked = ["--network", f"container:{db}", "--read-only", "--cap-drop=ALL", "--security-opt=no-new-privileges",
                  "-v", f"{project}:/project:ro", "-v", f"{mounted}:/secret:ro"]

        def command(*args):
            done = subprocess.run(["docker", "run", "--rm", *locked, "-e", "PGPASSWORD=" + password,
                                   "--entrypoint", "pg-gql", image, *args], capture_output=True, text=True, timeout=120)
            assert done.returncode == 0, (args, done.stdout, done.stderr)

        command("setup", "/project/project.json", "/project/targets.json")
        command("migrate", "/project/project.json", "/project/targets.json", "/project/migrations")

        # The init container's step: libpq refuses a passfile others can read.
        settings = {"DB_HOST": "localhost", "DB_PORT": "5432", "DB_NAME": "postgres", "DB_USER": "postgres",
                    "DB_PASSFILE": "/run/pg-gql/pgpass", "DB_SSLMODE": "verify-full", "DB_SSLROOTCERT": "/secret/ca.crt",
                    "ADMIN_SECRET": secret, "TRACKED_TABLES": "todo",
                    # It does not start without the console it is told to serve.
                    "MANAGEMENT_PORT": "9000", "CONSOLE_DIR": "/usr/share/pg-gql/console"}
        volume = docker("volume", "create")
        scope.callback(docker, "volume", "rm", volume)
        docker("run", "--rm", "--user", "0", "-v", f"{mounted}:/secret:ro", "-v", f"{volume}:/run/pg-gql", "--entrypoint",
               "install", image, "-o", "65532", "-m", "0600", "/secret/pgpass", "/run/pg-gql/pgpass")
        server = start(*locked, "-v", f"{volume}:/run/pg-gql:ro",
                       *[x for name, value in settings.items() for x in ("-e", f"PG_GQL_{name}={value}")], image)
        state = lambda what: docker("inspect", "-f", "{{.State." + what + "}}", server)
        try:
            replay.wait(lambda: state("Running") == "true" and replay.http_ok(public + "/readyz"), "server startup")
        except RuntimeError:
            raise AssertionError(subprocess.run(["docker", "logs", server], capture_output=True, text=True).stderr)

        def titles():
            return replay.post(public + "/v1/graphql", {"query": "{ todo { title } }"}, {"x-hasura-admin-secret": secret})

        assert titles()["body"] == {"data": {"todo": [{"title": "one"}]}}, titles()
        assert replay.post(public + "/v1/graphql", {"query": "{ todo { title } }"}, {})["status"] != 200
        docker("exec", server, "test", "-s", "/usr/share/doc/pg-gql/LICENSE", "-a", "-s", "/usr/share/doc/pg-gql/THIRD_PARTY_NOTICES.md",
               "-a", "-s", "/usr/share/pg-gql/console/licenses.txt")
        parts = json.loads(docker("exec", server, "cat", "/usr/share/doc/pg-gql/sbom.cdx.json"))["components"]
        assert {"zig", "react", "tailwindcss"} <= {part["name"] for part in parts}, parts
        process = docker("exec", server, "sh", "-c", "id -u; grep -E '^(CapEff|NoNewPrivs)' /proc/1/status").split()
        assert process == ["65532", "CapEff:", "0000000000000000", "NoNewPrivs:", "1"], process
        assert not subprocess.run(["docker", "exec", server, "touch", "/made"], capture_output=True).returncode == 0
        replay.wait(lambda: state("Health.Status") == "healthy", "the image's own health check")

        # Without the database it is alive but not ready, and needs no restart.
        admin = lambda sql: docker("exec", db, "psql", "-qAt", "-U", "postgres", "-d", "template1", "-c", sql)
        admin("ALTER DATABASE postgres ALLOW_CONNECTIONS false")
        admin("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = 'postgres'")
        replay.wait(lambda: not replay.http_ok(public + "/readyz"), "not ready")
        assert replay.http_ok(public + "/healthz")
        admin("ALTER DATABASE postgres ALLOW_CONNECTIONS true")
        replay.wait(lambda: replay.http_ok(public + "/readyz"), "ready again")
        assert titles()["status"] == 200

        began = time.monotonic()
        docker("stop", "-t", "30", server)
        assert state("ExitCode") == "0" and time.monotonic() - began < 20, state("ExitCode")
    print("container image passed: locked down, TLS, health, database outage and stop")


if __name__ == "__main__":
    main(sys.argv[1])
