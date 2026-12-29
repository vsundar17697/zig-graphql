"""Answers that servers share through a Redis (decision 0039), on Redis and Valkey.
A second server answers from the first one's work, nobody gets another's answer,
what is altered in the Redis is not believed, and one that hangs, dies, fills up or
refuses costs a request a short wait at most and never an error.

    zig build && python3 test/operations/shared_cache_e2e.py
"""
REDIS = "redis@sha256:7f7d30b7fdd09467bac58198a1f166dd69789d348d4fe859cccb20e0cf287fbe"
VALKEY = "valkey/valkey@sha256:082126f460d612af52b7266ca1b20e870a2f03487c680fabd1d6c053f6d2d6b1"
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

BIN = ROOT / "zig-out/bin/pg-gql-server"
CACHED = "query @cached(ttl: 300) { note(order_by: {id: asc}) { body } }"
BRIEF = "query @cached(ttl: 4) { note(order_by: {id: asc}) { body } }"
BIG = "query @cached(ttl: 300) { big(where: {id: {_eq: %d}}) { body } }"


def metadata(columns=("id", "owner", "body")):
    grant = [{"collection": "note", "columns": list(columns), "predicate": {"owner": {"_eq": {"session": "x-hasura-user-id"}}}},
             {"collection": "big", "columns": ["id", "body"], "predicate": {}}]
    return {"version": 1, "tables": ["note", "big"], "roles": [{"name": "reader", "select": grant}, {"name": "other", "select": grant}]}


def main():
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        password, secret, key = secrets.token_hex(16), secrets.token_hex(32), secrets.token_hex(32)

        def container(*args):
            started = replay.docker("run", "-d", *args)
            scope.callback(replay.docker, "rm", "-f", "-v", started)
            return started

        db = container("-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        replay.wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0, "database startup")
        db_port = replay.port(db, 5432)

        def psql(sql, name="app"):
            done = subprocess.run(["docker", "exec", "-i", db, "psql", "-qAt", "-v", "ON_ERROR_STOP=1", "-h", "127.0.0.1", "-U", "pggql", "-d", name],
                                  input=sql, capture_output=True, text=True, timeout=60)
            assert done.returncode == 0, (sql, done.stderr)
            return done.stdout.strip()

        for name in ("app", "twin"):
            psql(f"CREATE DATABASE {name}", "pggql")
            psql("CREATE TABLE note (id int PRIMARY KEY, owner text NOT NULL, body text NOT NULL); CREATE TABLE big (id int PRIMARY KEY, body text NOT NULL);"
                 f"INSERT INTO note VALUES (1, 'ann', 'first of {name}'), (2, 'bob', 'other');"
                 "INSERT INTO big VALUES (1, repeat('a', 900000)), (2, repeat('b', 1100000))", name)
            bind(name, "127.0.0.1", db_port, "pggql", password)

        def write(body):
            psql(f"UPDATE note SET body = '{body}' WHERE id = 1")

        def redis(where, *command, raw=False):
            done = subprocess.run(["docker", "exec", "-i", where, "sh", "-c", 'exec "$(command -v redis-cli || command -v valkey-cli)" "$@"', "-", "--no-auth-warning", "-a", password, *command],
                                  capture_output=True, timeout=20)
            assert done.returncode == 0, done.stderr
            return done.stdout if raw else done.stdout.decode().strip()

        files = 0

        def start(url, described=None, **more):
            nonlocal files
            files += 1
            path, log = directory / f"metadata-{files}.json", directory / f"server-{files}.log"
            path.write_text(json.dumps(described or metadata()))
            port, management = replay.free_port(), replay.free_port()
            clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
            settings = clean | dict(PG_GQL_DB_PORT=db_port, PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app", PG_GQL_ADMIN_SECRET=secret, PG_GQL_LISTEN_HOST="127.0.0.1",
                            PG_GQL_METADATA_FILE=str(path), PG_GQL_LISTEN_PORT=port, PG_GQL_MANAGEMENT_PORT=management, PG_GQL_REDIS_URL=url, PG_GQL_REDIS_KEY=key) | more
            with log.open("w") as sink:
                process = subprocess.Popen([BIN], stdout=sink, stderr=sink, env={k: v for k, v in settings.items() if v is not None})
            scope.callback(process.wait, timeout=30)
            scope.callback(process.kill)
            replay.wait(lambda: process.poll() is not None or replay.http_ok(f"http://127.0.0.1:{management}/readyz"), "server")
            return process, port, management, log

        class Server:
            def __init__(self, url, up=True, **more):
                self.process, self.port, self.management, self.log = start(url, **more)
                assert self.process.poll() is None, self.log.read_text()
                if up:
                    self.reached(1)

            def ask(self, query, user="ann", role="reader", variables=None, **headers):
                sent = dict({"x-hasura-admin-secret": secret, "x-hasura-role": role, "x-hasura-user-id": user}, **headers)
                return replay.post(f"http://127.0.0.1:{self.port}/v1/graphql", {"query": query, "variables": variables or {}}, sent)["body"]

            def body(self, *args, **who):
                answer = self.ask(*args, **who)
                assert "errors" not in answer, answer
                return answer["data"]["note"][0]["body"]

            def metric(self, name):
                request = urllib.request.Request(f"http://127.0.0.1:{self.management}/metrics", headers={"x-hasura-admin-secret": secret})
                with urllib.request.urlopen(request, timeout=20) as answer:
                    return int([line for line in answer.read().decode().splitlines() if line.startswith(f"pg_gql_shared_cache_{name} ")][0].split()[1])

            def reached(self, up):
                replay.wait(lambda: self.metric("up") == up, f"shared cache {'up' if up else 'down'}")

            def activate(self, described):
                url, headers = f"http://127.0.0.1:{self.management}/revision", {"x-hasura-admin-secret": secret, "content-type": "application/json"}
                with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=20) as answer:
                    current = json.load(answer)["revision"]
                body = json.dumps({"expected": current, "metadata": described}).encode()
                with urllib.request.urlopen(urllib.request.Request(url, body, headers), timeout=20) as answer:
                    assert answer.status == 200

        # A certificate authority, and a certificate for the host the servers name.
        def openssl(*args):
            subprocess.run(["openssl", *args], cwd=directory, check=True, capture_output=True)

        # Said in full, since macOS's own openssl has other defaults, which the server's TLS does not take.
        curve = ("-pkeyopt", "ec_paramgen_curve:P-256", "-pkeyopt", "ec_param_enc:named_curve")
        for authority in ("ca", "stranger"):
            openssl("req", "-x509", "-newkey", "ec", *curve, "-nodes", "-days", "2", "-subj", f"/CN={authority}",
                    "-addext", "basicConstraints=critical,CA:TRUE", "-keyout", f"{authority}.key", "-out", f"{authority}.crt")
        (directory / "names").write_text("subjectAltName=DNS:localhost\n")
        openssl("req", "-newkey", "ec", *curve, "-nodes", "-subj", "/CN=localhost", "-keyout", "server.key", "-out", "server.csr")
        openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.crt", "-CAkey", "ca.key", "-CAcreateserial", "-sha256", "-days", "2", "-extfile", "names", "-out", "server.crt")
        for path in directory.iterdir():
            path.chmod(0o644)
        directory.chmod(0o755)

        plain_port, tls_port = replay.free_port(), replay.free_port()
        plain = container("-p", f"127.0.0.1:{plain_port}:6379", REDIS, "redis-server", "--requirepass", password, "--save", "")
        secured = container("-p", f"127.0.0.1:{tls_port}:6380", "-v", f"{directory}:/tls:ro", VALKEY, "valkey-server", "--requirepass", password, "--save", "",
                            "--tls-port", "6380", "--tls-cert-file", "/tls/server.crt", "--tls-key-file", "/tls/server.key", "--tls-ca-cert-file", "/tls/ca.crt", "--tls-auth-clients", "no")
        for one in (plain, secured):
            replay.wait(lambda: "Ready to accept" in replay.docker("logs", one), "redis startup")

        def shares(where, url, **more):
            """The second answers from the first one's work, and forgets when the first would."""
            redis(where, "FLUSHALL")
            write("first")
            one, two = Server(url, **more), Server(url, **more)
            began = time.monotonic()
            assert one.body(BRIEF) == "first"
            write("second")
            time.sleep(1.5)
            assert two.body(BRIEF) == "first" and two.metric("hits_total") == 1
            assert one.metric("hits_total") == 0
            assert time.monotonic() - began < 3.5, "the machine is too slow for this check"
            # Its time was not started again by the second.
            time.sleep(4.3 - (time.monotonic() - began))
            assert two.body(BRIEF) == "second" and one.body(BRIEF) == "second"
            # A large answer fits, one over a server's own limit is not kept.
            for n, kept in ((1, True), (2, False)):
                before = two.metric("hits_total")
                assert one.ask(BIG % n) == two.ask(BIG % n) and two.metric("hits_total") - before == kept, n
            assert one.metric("failures_total") == two.metric("failures_total") == 0
            return one, two

        url = f"redis://:{password}@127.0.0.1:{plain_port}/3"
        tls = f"rediss://default:{password}@localhost:{tls_port}"
        shares(secured, tls, PG_GQL_REDIS_CA_FILE=str(directory / "ca.crt"), PG_GQL_REDIS_TIMEOUT_MS="200")
        one, two = shares(plain, url, PG_GQL_REDIS_TIMEOUT_MS="200")

        # Nobody else's: each of these asks the database.
        redis(plain, "FLUSHALL")
        write("shared")
        assert one.body(CACHED) == "shared"
        assert redis(plain, "-n", "3", "DBSIZE") == "1" and redis(plain, "DBSIZE") == "0"
        write("fresh")
        before = two.metric("hits_total")
        assert two.body(CACHED, user="bob") == "other"
        assert two.body(CACHED, role="other") == "fresh"
        assert two.body(CACHED, **{"x-hasura-team": "a"}) == "fresh"
        assert two.body(CACHED.replace("asc", "desc")) == "fresh"
        assert two.metric("hits_total") == before
        assert Server(url, PG_GQL_DB_NAME="twin").body(CACHED) == "first of twin"
        assert Server(url, PG_GQL_REDIS_KEY=secrets.token_hex(32)).body(CACHED) == "fresh"
        # Another revision, by its rules or by what it hides.
        narrower = metadata()
        narrower["roles"][0]["select"][0]["predicate"] = {"owner": {"_eq": "bob"}}
        assert Server(url, described=narrower).body(CACHED) == "other"
        two.activate(metadata(["id"]))
        assert "errors" in two.ask(CACHED)
        two.activate(metadata())
        # And the same question by the same person is still there.
        assert two.body(CACHED) == "shared"
        # What is not marked is never kept, nor is an error.
        before = redis(plain, "-n", "3", "DBSIZE")
        assert one.body("{ note { body } }") == "fresh" and "errors" in one.ask("query @cached { note(limit: -1) { body } }")
        assert redis(plain, "-n", "3", "DBSIZE") == before

        # Redis can read nothing in it, and what is put there is not believed.
        redis(plain, "FLUSHALL")
        write("private words")
        marked = [CACHED.replace("ttl: 300", f"ttl: {299 - n}") for n in range(4)]
        for query in marked[:2]:
            assert one.body(query) == "private words"
        names = redis(plain, "-n", "3", "KEYS", "*").split()
        assert len(names) == 2 and all(name.startswith("pggql:1:") and len(name) == 72 for name in names), names
        for name in names:
            held = redis(plain, "-n", "3", "GET", name, raw=True)
            assert b"private" not in held and b"note" not in held and b"ann" not in held
        write("the truth")
        lua = "redis.call('SELECT', 3); "
        # Each under the other's name; then a byte changed; then something else.
        redis(plain, "EVAL", lua + "local a, b = redis.call('GET', KEYS[1]), redis.call('GET', KEYS[2]); redis.call('SET', KEYS[1], b, 'PX', 200000); redis.call('SET', KEYS[2], a, 'PX', 200000)", "2", *names)
        rejected = two.metric("rejected_total")
        for query in marked[:2]:
            assert two.body(query) == "the truth"
        assert two.metric("rejected_total") - rejected == 2
        for damage in ("redis.call('SETRANGE', k, 60, 'x')", "redis.call('SET', k, 'short', 'PX', 200000)", "redis.call('SET', k, '', 'PX', 200000)",
                       "redis.call('SET', k, string.rep('z', 3000000), 'PX', 200000)", "redis.call('DEL', k); redis.call('LPUSH', k, 'list'); redis.call('PEXPIRE', k, 200000)"):
            assert one.body(CACHED.replace("ttl: 300", "ttl: 300, refresh: true")) == "the truth"
            redis(plain, "EVAL", lua + f"for _, k in ipairs(redis.call('KEYS', '*')) do {damage} end return 1", "0")
            fresh = Server(url)
            assert fresh.body(CACHED) == "the truth", damage
            fresh.process.kill()
        # An old answer put back with a new time.
        redis(plain, "FLUSHALL")
        write("old")
        # Asked nowhere above, so neither server has it in its own memory.
        replayed = "query @cached(ttl: 4) { note(limit: 9) { body } }"
        assert one.body(replayed) == "old"
        redis(plain, "EVAL", lua + "for _, k in ipairs(redis.call('KEYS', '*')) do redis.call('PEXPIRE', k, 200000) end return 1", "0")
        write("new")
        time.sleep(4.2)
        assert two.body(replayed) == "new"

        # Hung, under load: short waits, no errors, and back by itself.
        steady = Server(url)
        problems, slow, stop = [], [], threading.Event()

        def load(number):
            count = 0
            while not stop.is_set():
                count += 1
                began = time.monotonic()
                answer = steady.ask(f"query @cached {{ note(limit: {number * 100000 + count}) {{ body }} }}")
                slow.append(time.monotonic() - began)
                if "errors" in answer or answer["data"]["note"][0]["body"] != "new":
                    problems.append(answer)

        askers = [threading.Thread(target=load, args=(n,)) for n in range(1, 9)]
        [asker.start() for asker in askers]
        time.sleep(1)
        assert steady.metric("failures_total") == 0
        for broke, mended in (("pause", "unpause"), ("kill", "start")):
            failures = steady.metric("failures_total")
            slow.clear()
            replay.docker(broke, plain)
            steady.reached(0)
            time.sleep(3)
            assert not problems and len(slow) > 200, (broke, problems[:2], len(slow))
            # 25 ms for each connection that was open, once; the rest is the machine's.
            waited = sorted(slow)
            assert waited[len(waited) // 2] < 0.05 and sum(one > 0.2 for one in slow) <= 16, (broke, waited[-20:])
            assert steady.metric("failures_total") - failures <= 16, broke
            assert replay.http_ok(f"http://127.0.0.1:{steady.management}/readyz"), broke
            replay.docker(mended, plain)
            steady.reached(1)
        stop.set()
        [asker.join() for asker in askers]
        assert not problems, problems[:2]
        steady.body(CACHED)
        held = steady.metric("hits_total")
        assert Server(url).body(CACHED) == "new"
        assert steady.process.poll() is None and held == 0

        # Full, it keeps nothing new and nobody notices.
        redis(plain, "CONFIG", "SET", "maxmemory-policy", "noeviction")
        redis(plain, "CONFIG", "SET", "maxmemory", "1")
        full = Server(url)
        assert [full.body(query) for query in marked] == ["new"] * 4
        redis(plain, "CONFIG", "SET", "maxmemory", "0")

        # Not there, not letting in, or not who it says: served without.
        nobody = replay.free_port()
        for wrong, more in ((f"redis://127.0.0.1:{nobody}", {}), (f"redis://:wrong@127.0.0.1:{plain_port}", {}), (f"redis://nowhere.invalid:{nobody}", {}),
                            (tls, {"PG_GQL_REDIS_CA_FILE": str(directory / "stranger.crt")}), (tls, {}),
                            (tls.replace("localhost", "127.0.0.1"), {"PG_GQL_REDIS_CA_FILE": str(directory / "ca.crt")})):
            alone = Server(wrong, up=False, **more)
            assert alone.body(CACHED) == "new" and alone.metric("up") == 0, wrong
            time.sleep(0.5)
            text = alone.log.read_text()
            assert alone.metric("up") == 0 and "shared cache not reached" in text and password not in text and "wrong@" not in text, (wrong, text)
            alone.process.terminate()
            assert alone.process.wait(timeout=15) == 0, wrong

        # A mistake is said at the start.
        for error, settings in (("RedisKeyRequired", {"PG_GQL_REDIS_KEY": None}), ("RedisKeyRequired", {"PG_GQL_REDIS_KEY": "short"}),
                                ("RedisUrlRequired", {"PG_GQL_REDIS_URL": None}), ("InvalidRedisUrl", {"PG_GQL_REDIS_URL": "http://127.0.0.1"}),
                                ("InvalidRedisUrl", {"PG_GQL_REDIS_CA_FILE": "/nowhere"}), ("InvalidPositiveConfiguration", {"PG_GQL_REDIS_TIMEOUT_MS": "1001"})):
            process, _, _, log = start(settings.pop("PG_GQL_REDIS_URL", url), **settings)
            assert process.poll() not in (None, 0) and error in log.read_text(), (error, log.read_text())
    print("shared cache passed: one server's answer serves another, nobody's reaches somebody else, and a lost Redis costs only time")


if __name__ == "__main__":
    main()
