"""examples/photos under load, on Hasura v2 and on pg-gql: the application's own
operations with its own permissions, as many people.

    zig build -Doptimize=ReleaseSafe && (cd examples/photos/web && npm ci) && python3 test/perf/photos.py OUT.json

Each engine has a database of its own, so writes do not meet. Read as baseline.py
is: latency from when each request was due, on an otherwise idle machine. The
load comes from the same machine.

PostgreSQL does not wait for its disk here. That wait is the same for both
engines, and on a shared runner a pause in it hid what they cost themselves.
"""
import json
import multiprocessing
import os
from pathlib import Path
import platform
import random
import select
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
for place in ("test", "test/perf", "test/app", "test/replay", "test/http"):
    sys.path.insert(0, str(ROOT / place))
import baseline  # noqa: E402
import photos_test  # noqa: E402
import replay  # noqa: E402
from subscriptions_e2e import Client as Socket  # noqa: E402

PEOPLE, POSTS = 2000, 50000
SECONDS = int(os.environ.get("BASELINE_SECONDS", "15"))
WATCHERS = 200
SEED = f"""
SET session_replication_role = replica;
INSERT INTO person SELECT 'p' || n, 'person.' || n, 'Person ' || n, 'About ' || n, n % 10 = 0 FROM generate_series(1, {PEOPLE}) n;
INSERT INTO follow SELECT 'p' || a, 'p' || b, true FROM (SELECT DISTINCT a, 1 + (a * 7 + k * k * 13) % {PEOPLE} b
  FROM generate_series(1, {PEOPLE}) a, generate_series(1, 60) k) x WHERE a <> b;
INSERT INTO post SELECT n, 'p' || 1 + n * 7919 % {PEOPLE}, 'Picture ' || n || ' #tag' || n % 500, '2026-01-01'::timestamptz + n * interval '1 minute'
  FROM generate_series(1, {POSTS}) n;
SELECT setval('post_id_seq', {POSTS});
INSERT INTO photo SELECT id, k, 'data:image/jpeg;base64,' || repeat(md5(id::text || k), 64), 'A picture' FROM post, generate_series(0, 1) k;
INSERT INTO post_tag SELECT id, 'tag' || id % 500 FROM post;
INSERT INTO reaction SELECT DISTINCT 1 + (n * 31 + n / 7) % {POSTS}, 'p' || 1 + n * 17 % {PEOPLE} FROM generate_series(1, 500000) n;
INSERT INTO comment (post_id, author_id, body) SELECT 1 + n * 37 % {POSTS}, 'p' || 1 + n * 11 % {PEOPLE}, 'Comment ' || n FROM generate_series(1, 200000) n;
INSERT INTO notification (person_id, actor_id, kind, post_id, seen) SELECT 'p' || 1 + n % {PEOPLE}, 'p' || 1 + n * 3 % {PEOPLE}, 'like', 1 + n % {POSTS}, n % 3 = 0
  FROM generate_series(1, 100000) n WHERE n % {PEOPLE} <> n * 3 % {PEOPLE};
RESET session_replication_role;
VACUUM ANALYZE;
"""
one = lambda r: r.randrange(1, POSTS + 1)
IMAGE = "data:image/jpeg;base64," + "A" * 40000
# title: (document, requests per second, variables of person `me`)
LOADS = {
    "Own profile, by key": ("ME", 200, lambda r, me: {"me": me}),
    "Feed page": ("FEED", 100, lambda r, me: {"me": me, "before": 2147483647}),
    "One post": ("ONE_POST", 200, lambda r, me: {"me": me, "id": one(r)}),
    "Profile": ("PROFILE", 100, lambda r, me: {"me": me, "username": f"person.{r.randrange(1, PEOPLE + 1)}"}),
    "One tag, most liked": ("EXPLORE", 40, lambda r, me: {"where": {"tags": {"tag": {"_eq": f"tag{r.randrange(500)}"}}}}),
    "Everything, most liked": ("EXPLORE", 1, lambda r, me: {"where": {}}),
    "People search": ("SEARCH", 100, lambda r, me: {"text": f"on.{r.randrange(10, 200)}"}),
    "Like": ("LIKE", 100, lambda r, me: {"id": 10 + r.randrange(POSTS // 10) * 10}),
    "Comment": ("SAY", 100, lambda r, me: {"id": 10 + r.randrange(POSTS // 10) * 10, "body": "Nice"}),
    "Comment refused": ("SAY", 100, lambda r, me: {"id": 1 + r.randrange(POSTS // 10) * 10, "body": "Nice"}),
    "Share 4 photos (160 KB)": ("SHARE", 20, lambda r, me: {"caption": "New #new", "photos": [
        {"position": n, "image": IMAGE, "alt": ""} for n in range(4)]}),
}
WRITES = {"Like", "Comment", "Comment refused", "Share 4 photos (160 KB)"}
FASTEST = ("Own profile, by key", "Feed page", "One post", "Like")


PLAIN = baseline.Client


class Person(PLAIN):
    """A connection that asks as somebody else each time."""
    documents, load = {}, None

    def request(self, seed):
        rng = random.Random(seed)
        # Posts that end in 0 are by people whose account is public.
        me = f"p{rng.randrange(1, PEOPLE + 1)}"
        self.headers["x-hasura-user-id"] = me
        document, _, variables = LOADS[self.load]
        body = json.dumps({"query": self.documents[document], "variables": variables(rng, me)}).encode()
        try:
            raw = super().request(body)
            failed = b'"errors"' in raw[:200]
        except RuntimeError as error:
            # The answer this load is after; a few of its people follow the author.
            if self.load == "Comment refused" and "heck" in str(error):
                return b""
            raise
        if failed:
            raise RuntimeError(raw[:300])
        return raw


def hammer(port, headers, documents, load, connections, seconds, offset, answers):
    import threading
    Person.documents, Person.load = documents, load
    counts, failures = [], []

    def run(number):
        client, end, count = Person(port, dict(headers)), time.time() + seconds, 0
        while time.time() < end:
            try:
                client.request(offset * 10**9 + number * 10**7 + count)
                count += 1
            except RuntimeError as error:
                failures.append(str(error))
        counts.append(count)
    threads = [threading.Thread(target=run, args=(n,)) for n in range(connections)]
    [t.start() for t in threads], [t.join() for t in threads]
    answers.put((sum(counts), len(failures)))


def fastest(port, headers, documents, load, offset, seconds=8):
    """As many as it answers, for 32 connections that ask again at once."""
    answers = multiprocessing.Queue()
    askers = [multiprocessing.Process(target=hammer, args=(port, headers, documents, load, 8, seconds, offset + n, answers)) for n in range(4)]
    [p.start() for p in askers]
    found = [answers.get() for _ in askers]
    [p.join() for p in askers]
    return round(sum(count for count, _ in found) / seconds), sum(failed for _, failed in found)


def watch(port, headers, documents, usage):
    """People who follow the comments of ten posts, and how soon they hear of one."""
    sockets = []
    for n in range(WATCHERS):
        socket = Socket(int(port))
        socket.send({"type": "connection_init", "payload": {"headers": {**headers, "x-hasura-user-id": f"p{n + 1}"}}})
        while socket.read()["type"] != "connection_ack":
            pass
        socket.send({"type": "subscribe", "id": "1", "payload": {"query": documents["TALK"], "variables": {"id": 10 + n % 10 * 10}}})
        sockets.append(socket)

    def answer(socket):
        while (message := socket.read(timeout=20))["type"] in ("ping", "pong"):
            if message["type"] == "ping":
                socket.send({"type": "pong"})
        assert message["type"] == "next" and "errors" not in message["payload"], message
        return message["payload"]["data"]["comment"]
    [answer(socket) for socket in sockets]
    time.sleep(3)
    before = usage()
    # Pings are answered, as a browser does: a server hangs up on who does not.
    until = time.monotonic() + SECONDS
    while (left := until - time.monotonic()) > 0:
        for socket in select.select(sockets, [], [], left)[0]:
            while True:
                opcode, data = socket.raw()
                if opcode == 9:
                    socket.socket.sendall(socket.frame(10, data))
                else:
                    assert opcode == 1 and (kind := json.loads(data)["type"]) in ("ping", "pong"), (opcode, data)
                    if kind == "ping":
                        socket.send({"type": "pong"})
                if not socket.buffer:
                    break
    after = usage()
    heard, writer = [], PLAIN(port, dict(headers))
    for turn in range(10):
        time.sleep(0.37)
        body = {"query": documents["SAY"], "variables": {"id": 10 + turn * 10, "body": f"turn {turn}"}}
        writer.request(json.dumps(body).encode())
        began = time.perf_counter()
        for socket in sockets[turn::10]:
            assert answer(socket)[-1]["body"] == f"turn {turn}"
            heard.append((time.perf_counter() - began) * 1000)
    [socket.socket.close() for socket in sockets]
    return {"heard_ms": baseline.percentiles(heard), "engine_core_percent": round((after[0] - before[0]) / SECONDS * 100, 1),
            "db_core_percent": round((after[1] - before[1]) / SECONDS * 100, 1), "engine_rss_mb": after[2]}


def main():
    source = json.loads((photos_test.PHOTOS / "hasura/metadata.json").read_text())
    metadata = json.loads((photos_test.PHOTOS / "project/metadata.json").read_text())
    documents = json.loads(subprocess.run(["node", "--experimental-strip-types", "--input-type=module", "-e", photos_test.DOCUMENTS],
                                          cwd=photos_test.PHOTOS / "web", check=True, capture_output=True, text=True).stdout)
    seed = (photos_test.PHOTOS / "migrations/0001_photos.sql").read_text() + SEED
    report = {"system": platform.platform(), "cpus": os.cpu_count(), "load_before": os.getloadavg(), "seconds": SECONDS,
              "loads": {}, "fastest": {}, "live": {}}

    def configure(_, admin):
        admin({"type": "replace_metadata", "version": 2, "args": {"allow_inconsistent_metadata": False, "metadata": source}})

    def observe(urls, key, psql):
        for setting in ("ALTER SYSTEM SET fsync = off", "SELECT pg_reload_conf()"):
            psql("pggql", setting)
        ports = {engine: url.rsplit(":", 1)[1] for engine, url in urls.items()}
        headers = {"Content-Type": "application/json", "x-hasura-admin-secret": key, "x-hasura-role": "user", "x-hasura-user-id": "p1"}
        database = baseline.docker("ps", "-q", "--filter", "ancestor=" + replay.POSTGRES)
        hasura = baseline.docker("ps", "-q", "--filter", "ancestor=" + replay.HASURA)
        ours = subprocess.check_output(["pgrep", "-f", "zig-out/bin/pg-gql-server"], text=True).split()[0]

        def usage(engine):
            cpu, rss = (baseline.container_cpu(hasura), baseline.container_rss_mb(hasura)) if engine == "hge" else baseline.process_usage(ours)
            return cpu, baseline.container_cpu(database), rss
        baseline.Client, baseline.body_of = Person, lambda _, rng: rng.getrandbits(48)
        Person.documents = documents
        for title, (_, rate, _) in LOADS.items():
            Person.load = title
            entry = report["loads"][title] = {"rate": rate}
            if title not in WRITES:
                found = [json.loads(Person(ports[engine], dict(headers)).request(seed)) for seed in range(5) for engine in ports]
                assert found[::2] == found[1::2], title
            for engine in ports:
                baseline.paced(ports[engine], dict(headers), title, rate, 3)  # warm up
                before = usage(engine)
                result = entry[engine] = baseline.paced(ports[engine], dict(headers), title, rate, SECONDS)
                after = usage(engine)
                result.update(engine_cpu_ms=round((after[0] - before[0]) * 1000 / result["n"], 2),
                              db_cpu_ms=round((after[1] - before[1]) * 1000 / result["n"], 2), engine_rss_mb=after[2])
                print(title, engine, json.dumps(result), flush=True)
        for title in FASTEST:
            report["fastest"][title] = {engine: fastest(ports[engine], headers, documents, title, 1 + 10 * n) for n, engine in enumerate(ports)}
            print("fastest", title, report["fastest"][title], flush=True)

        for engine in ports:
            report["live"][engine] = watch(ports[engine], headers, documents, lambda: usage(engine))
            print("live", engine, report["live"][engine], flush=True)

    replay.run_engines([], metadata, seed, configure, observe=observe, server={"PG_GQL_POOL_SIZE": "16"},
                       hasura={"HASURA_GRAPHQL_PG_CONNECTIONS": "16", "HASURA_GRAPHQL_ENABLED_LOG_TYPES": "startup"})
    Path(sys.argv[1]).write_text(json.dumps(report, indent=1) + "\n")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main()
