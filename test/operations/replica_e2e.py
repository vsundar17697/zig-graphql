"""Source routing (G6.04): queries read a replica only while it keeps up and is
a standby, writes and consistency-sensitive reads never do, each pool has its
own size, and a rotated password or CA needs no restart.

    zig build && python3 test/operations/replica_e2e.py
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
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test", "test/replay"):
    sys.path.insert(0, str(ROOT / directory))
from bind import bind  # noqa: E402
import replay  # noqa: E402

BIN = ROOT / "zig-out/bin"
QUERY = "{ todo(order_by: {id: asc}) { title } }"


def main():
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        password, secret = secrets.token_hex(16), secrets.token_hex(32)
        network = "pggql-replica-" + secrets.token_hex(6)
        replay.docker("network", "create", network)
        scope.callback(replay.docker, "network", "rm", network)
        primary = replay.docker("run", "-d", "--network", network, "--network-alias", "primary", "-p", "127.0.0.1::5432",
                                "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(replay.docker, "rm", "-f", "-v", primary)

        def psql(sql, container=primary, database="app"):
            done = subprocess.run(["docker", "exec", "-i", container, "psql", "-qAt", "-v", "ON_ERROR_STOP=1", "-U", "pggql", "-d", database],
                                  input=sql, capture_output=True, text=True, timeout=60)
            assert done.returncode == 0, (sql, done.stderr)
            return done.stdout.strip()

        def ready(container):
            return subprocess.run(["docker", "exec", container, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0

        replay.wait(lambda: ready(primary), "primary startup")
        port = replay.port(primary, 5432)
        replay.docker("exec", primary, "bash", "-c", 'echo "host replication all all scram-sha-256" >> "$PGDATA/pg_hba.conf"')
        psql("SELECT pg_reload_conf()", database="pggql")
        psql("CREATE DATABASE app", database="pggql")
        psql("CREATE TABLE todo (id int PRIMARY KEY, title text NOT NULL); INSERT INTO todo VALUES (1, 'a');"
             "CREATE ROLE app LOGIN PASSWORD 'one'; GRANT SELECT, INSERT, DELETE ON todo TO app")
        bind("app", "127.0.0.1", port, "pggql", password)
        # A fixed port, so that a restarted standby answers where it did.
        standby = replay.docker("run", "-d", "--network", network, "-p", f"127.0.0.1:{replay.free_port()}:5432", "--user", "postgres",
                                "-e", "PGPASSWORD=" + password, "--entrypoint", "bash", replay.POSTGRES, "-c",
                                "{ test -f /tmp/data/PG_VERSION || pg_basebackup -h primary -U pggql -D /tmp/data -R -X stream -c fast; } "
                                "&& chmod 700 /tmp/data && "
                                "exec postgres -D /tmp/data")
        scope.callback(replay.docker, "rm", "-f", "-v", standby)
        try:
            replay.wait(lambda: ready(standby), "standby startup")
        except RuntimeError:
            raise AssertionError(subprocess.run(["docker", "logs", standby], capture_output=True, text=True).__dict__.__repr__()[-1800:] + replay.docker("inspect", "-f", "{{.State.Status}} {{.State.ExitCode}}", standby))
        standby_port = replay.port(standby, 5432)

        passfile = directory / "pgpass"

        def secret_is(word):
            passfile.write_text(f"*:*:app:app:{word}\n")
            passfile.chmod(0o600)

        secret_is("one")
        metadata = directory / "metadata.json"
        metadata.write_text(json.dumps({"version": 1, "tables": ["todo"]}))
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        environment = dict(clean, PG_GQL_DB_NAME="app", PG_GQL_DB_USER="app", PG_GQL_DB_PASSFILE=str(passfile),
                           PG_GQL_ADMIN_SECRET=secret, PG_GQL_LISTEN_HOST="127.0.0.1", PG_GQL_METADATA_FILE=str(metadata))

        def serve(fails=False, **more):
            public, management = replay.free_port(), replay.free_port()
            log = open(directory / f"server-{public}.log", "w+")
            scope.callback(log.close)
            process = subprocess.Popen([BIN / "pg-gql-server"], stdout=subprocess.DEVNULL, stderr=log, env=dict(
                environment, PG_GQL_LISTEN_PORT=public, PG_GQL_MANAGEMENT_PORT=management, **more))
            scope.callback(process.wait, timeout=30)
            scope.callback(process.kill)
            if fails:
                assert process.wait(timeout=30) != 0
                log.seek(0)
                return log.read()
            replay.wait(lambda: process.poll() is None and replay.http_ok(f"http://127.0.0.1:{management}/healthz"), "server")

            def ask(query=QUERY, **headers):
                return replay.post(f"http://127.0.0.1:{public}/v1/graphql", {"query": query},
                                   dict({"x-hasura-admin-secret": secret}, **headers))["body"]

            def get(path, **headers):
                request = urllib.request.Request(f"http://127.0.0.1:{public}{path}",
                                                 headers=dict({"x-hasura-admin-secret": secret}, **headers))
                with urllib.request.urlopen(request, timeout=20) as answer:
                    return json.loads(answer.read())

            ask.get = get

            def metric(name):
                request = urllib.request.Request(f"http://127.0.0.1:{management}/metrics", headers={"x-hasura-admin-secret": secret})
                with urllib.request.urlopen(request, timeout=20) as answer:
                    return int([line for line in answer.read().decode().splitlines() if line.startswith(name + " ")][0].split()[1])

            return ask, metric

        replicated = {"PG_GQL_DB_PORT": port, "PG_GQL_DB_HOST": "127.0.0.1", "PG_GQL_REPLICA_HOST": "127.0.0.1",
                      "PG_GQL_REPLICA_PORT": standby_port, "PG_GQL_REPLICA_MAX_LAG_MS": "3000",
                      "PG_GQL_POOL_SIZE": "5", "PG_GQL_REPLICA_POOL_SIZE": "3"}
        for refused in ("100", "3600000"):
            said = serve(fails=True, **dict(replicated, PG_GQL_REPLICA_MAX_LAG_MS=refused))
            assert "InvalidReplicaLag" in said, said[-1500:]
        ask, metric = serve(**replicated)

        def titles(**headers):
            answer = ask(**headers)
            assert "errors" not in answer, answer
            return [row["title"] for row in answer["data"]["todo"]]

        def usable(wanted):
            replay.wait(lambda: metric("pg_gql_replica_usable") == wanted, f"replica usable {wanted}")

        usable(1)
        assert (metric("pg_gql_db_pool_capacity"), metric("pg_gql_db_replica_pool_capacity")) == (5, 3)
        before = metric("pg_gql_replica_reads_total")
        assert titles() == ["a"] and metric("pg_gql_replica_reads_total") == before + 1
        assert titles(**{"x-pg-gql-consistency": "primary"}) == ["a"]
        assert ask('mutation { insert_todo(objects: [{id: 2, title: "b"}]) { returning { title } } }')["data"] \
            == {"insert_todo": {"returning": [{"title": "b"}]}}
        assert metric("pg_gql_replica_reads_total") == before + 1
        replay.wait(lambda: titles() == ["a", "b"], "replication")

        # Behind by less than the bound it is read; by more, it is not.
        psql("SELECT pg_wal_replay_pause()", standby)
        psql("INSERT INTO todo VALUES (3, 'c')")
        began = time.monotonic()
        assert titles() == ["a", "b"] and titles(**{"x-pg-gql-consistency": "primary"}) == ["a", "b", "c"]
        usable(0)
        assert 1.5 < time.monotonic() - began < 15
        assert titles() == ["a", "b", "c"]
        psql("SELECT pg_wal_replay_resume()", standby)
        usable(1)

        # A replica that answers nothing costs no read its answer.
        replay.docker("pause", standby)
        try:
            usable(0)
            assert titles() == ["a", "b", "c"]
        finally:
            replay.docker("unpause", standby)
        usable(1)

        # A standby restarted under load costs no read its answer.
        restarting = threading.Thread(target=replay.docker, args=("restart", "-t", "1", standby))
        restarting.start()
        while restarting.is_alive():
            assert titles() == ["a", "b", "c"]
        usable(1)

        # Routes send a caller's queries where the metadata says.
        def role(name):
            return {"name": name, "select": [{"collection": "todo", "columns": ["id", "title"]}]}

        routed = directory / "routed.json"

        def declare(*routing):
            routed.write_text(json.dumps({"version": 1, "tables": ["todo"], "endpoints": [{
                "name": "report", "method": "GET", "path": "/api/v1/report",
                "query": "query Report { todo(order_by: {id: asc}) { title } }"}],
                                          "roles": [role("reporter"), role("editor"), role("viewer")], "routing": list(routing)}))

        connections = directory / "connections.json"
        connections.write_text(json.dumps({"connections": {"reports": {
            "host": "127.0.0.1", "port": int(standby_port), "pool_size": 2, "max_lag_ms": 60000}}}))
        with_reports = dict(replicated, PG_GQL_METADATA_FILE=str(routed), PG_GQL_CONNECTIONS_PATH=str(connections))
        for wrong, said in (({"role": "viewer", "to": "missing"}, "UnknownConnection"), ({"role": "nobody", "to": "primary"}, "UnknownRole"),
                            ({"session": {"region": "eu"}, "to": "reports"}, "InvalidRoute")):
            declare(wrong)
            refused = serve(fails=True, **with_reports)
            assert said in refused, (said, refused[-1500:])
        for wrong in ({"headers": {"": "x"}, "to": "reports"}, {"operation": "", "to": "reports"}):
            declare(wrong)
            assert "InvalidRoute" in serve(fails=True, **with_reports), wrong
        declare({"headers": {"x-read-from": "primary"}, "to": "primary"}, {"headers": {"X-Read-From": "reports"}, "to": "reports"},
                {"operation": "Report", "to": "reports"},
                {"role": "editor", "to": "primary"}, {"role": "reporter", "to": "reports"},
                {"session": {"x-hasura-region": "eu"}, "to": "reports"})
        ask, metric = serve(**with_reports)
        replay.wait(lambda: metric("pg_gql_replica_usable") == 1
                    and metric('pg_gql_connection_usable{connection="reports"}') == 1, "both standbys")

        def as_role(name, **headers):
            return titles(**{"x-hasura-role": name}, **headers)

        cached = "query @cached(ttl: 60) { todo(order_by: {id: asc}) { title } }"
        psql("SELECT pg_wal_replay_pause()", standby)
        psql("INSERT INTO todo VALUES (5, 'e')")
        began = time.monotonic()
        stale, fresh = ["a", "b", "c"], ["a", "b", "c", "e"]
        assert as_role("editor") == fresh and as_role("reporter") == stale and as_role("viewer") == stale
        assert [row["title"] for row in ask(cached, **{"x-hasura-role": "viewer"})["data"]["todo"]] == stale
        # Nothing kept is served to a caller who asks for the primary's.
        primary_only = {"x-hasura-role": "viewer", "x-pg-gql-consistency": "primary"}
        assert [row["title"] for row in ask(cached, **primary_only)["data"]["todo"]] == fresh
        assert as_role("reporter", **{"x-pg-gql-consistency": "primary"}) == fresh
        # Past the replica's bound, the connection with a longer one is still read.
        replay.wait(lambda: metric("pg_gql_replica_usable") == 0, "the replica behind")
        assert time.monotonic() - began < 30
        assert as_role("viewer") == fresh and as_role("reporter") == stale
        assert as_role("viewer", **{"x-hasura-region": "eu"}) == stale
        # By a header the caller sends, or the name of the operation.
        assert as_role("viewer", **{"x-read-from": "reports"}) == stale
        assert as_role("viewer", **{"x-read-from": "REPORTS"}) == fresh
        named = "query Report { todo(order_by: {id: asc}) { title } }"
        viewer = {"x-hasura-role": "viewer"}
        assert [row["title"] for row in ask(named, **viewer)["data"]["todo"]] == stale
        assert [row["title"] for row in ask(named.replace("Report", "Other"), **viewer)["data"]["todo"]] == fresh
        assert [row["title"] for row in ask.get("/api/v1/report", **viewer)] == stale
        # What one destination answered is not served to a caller sent elsewhere.
        kept = "query @cached(ttl: 60) { todo(order_by: {id: desc}) { title } }"
        def cached_titles(**more):
            return [row["title"] for row in ask(kept, **{"x-hasura-role": "reporter"}, **more)["data"]["todo"]]
        assert cached_titles() == stale[::-1]
        assert cached_titles(**{"x-read-from": "primary"}) == fresh[::-1]
        assert cached_titles() == stale[::-1]
        psql("SELECT pg_wal_replay_resume()", standby)
        replay.wait(lambda: as_role("reporter") == fresh, "replayed")
        psql("DELETE FROM todo WHERE id = 5")
        replay.wait(lambda: titles() == ["a", "b", "c"], "replayed")
        ask, metric = serve(**replicated)
        usable(1)

        # Promoted, it has a history of its own and is never read again.
        psql("SELECT pg_promote()", standby)
        usable(0)
        psql("INSERT INTO todo VALUES (4, 'diverged')", standby)
        time.sleep(1)
        assert metric("pg_gql_replica_usable") == 0 and titles() == ["a", "b", "c"]

        # A rotated password is read for the next connection.
        psql("ALTER ROLE app PASSWORD 'two'")
        secret_is("two")
        psql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = 'app'")
        replay.wait(lambda: "errors" not in ask(), "the new password")
        assert titles() == ["a", "b", "c"]

        # And a rotated CA: the old root refuses the new certificate until the
        # file holds the new one.
        def certificate(name):
            made = directory / name
            subprocess.run([ROOT / "test/tls/gen-certs.sh", made], check=True, stdout=subprocess.DEVNULL)
            for file in ("server.crt", "server.key"):
                replay.docker("cp", str(made / file), f"{primary}:/var/lib/postgresql/{name}-{file}")
            replay.docker("exec", primary, "bash", "-c",
                          f"chown postgres /var/lib/postgresql/{name}-server.*; chmod 600 /var/lib/postgresql/{name}-server.key")
            return made / "ca.crt"

        root = directory / "root.crt"
        root.write_bytes(certificate("first").read_bytes())

        def serving(name):
            psql(f"ALTER SYSTEM SET ssl_cert_file = '/var/lib/postgresql/{name}-server.crt'", database="pggql")
            psql(f"ALTER SYSTEM SET ssl_key_file = '/var/lib/postgresql/{name}-server.key'", database="pggql")
            psql("ALTER SYSTEM SET ssl = on", database="pggql")
            psql("SELECT pg_reload_conf()", database="pggql")
            time.sleep(1)
            psql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = 'app'")

        serving("first")
        ask, metric = serve(PG_GQL_DB_HOST="localhost", PG_GQL_DB_PORT=port, PG_GQL_DB_SSLMODE="verify-full",
                            PG_GQL_DB_SSLROOTCERT=str(root))
        assert titles() == ["a", "b", "c"]
        assert psql("SELECT bool_and(ssl) FROM pg_stat_ssl JOIN pg_stat_activity USING (pid) WHERE usename = 'app' "
                    "AND datname = 'app' AND client_addr IS NOT NULL AND backend_start > now() - interval '5 seconds'") == "t"
        second = certificate("second")
        serving("second")
        replay.wait(lambda: "errors" in ask(), "the unknown CA refused")
        assert "errors" in ask()
        root.write_bytes(second.read_bytes())
        replay.wait(lambda: "errors" not in ask(), "the new CA")
        assert titles() == ["a", "b", "c"]
    print("replica routing passed: bounded lag, outage, restart, routes, promotion, pool budgets, rotated password and CA")


if __name__ == "__main__":
    main()
