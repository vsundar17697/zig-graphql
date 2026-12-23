"""Release rehearsal (G3.14) on disposable containers: capacity, a burst at twice
it, slow clients, a database outage, schema drift, restore, then a soak. The soak
has subscribers whose every answer is checked, restarts the database twice and
changes the metadata every tenth of its length.

    zig build -Doptimize=ReleaseSafe --prefix <release>
    python3 test/soak/rehearsal.py --bin <release>/bin --out <directory> --hours 24

Every window is appended to <directory>/windows.jsonl and the verdict written to
<directory>/report.json. A failed expectation is recorded and ends non-zero.
"""
import argparse
import contextlib
import hashlib
import http.client
import json
import multiprocessing
import os
from pathlib import Path
import platform
import queue
import random
import secrets
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
sys.path.insert(0, str(ROOT / "test/soak"))
from replay import POSTGRES, bind, docker, free_port, http_ok, port, wait  # noqa: E402
import followers  # noqa: E402

BIN = ROOT / "zig-out/bin"
SEED = """
CREATE TABLE shop (id int PRIMARY KEY, name text NOT NULL);
CREATE TABLE item (id bigserial PRIMARY KEY, shop_id int NOT NULL REFERENCES shop, title text NOT NULL,
  n int NOT NULL DEFAULT 0, loaded boolean NOT NULL DEFAULT false);
CREATE INDEX item_shop ON item (shop_id, id);
INSERT INTO shop SELECT g, 'shop ' || g FROM generate_series(1, 50) g;
INSERT INTO item (shop_id, title, n) SELECT 1 + g % 50, 'item ' || g, g % 100 FROM generate_series(1, 20000) g;
""" + followers.SEED
COLUMNS = ["id", "shop_id", "title", "n", "loaded"]
METADATA = {
    "version": 1, "tables": ["shop", "item", "counter", "ledger"], "pages": ["item"], "global_ids": [{"table": "item", "type": "item"}],
    "endpoints": [{"name": "item", "method": "GET", "path": "/api/v1/items/{id}",
                   "query": "query($id: bigint!) { item_by_pk(id: $id) { id title n } }"}],
    "roles": [{"name": "user", "select": [
        {"collection": "shop", "columns": ["id", "name"], "predicate": {}},
        {"collection": "item", "columns": COLUMNS, "predicate": {}, "insert_columns": ["shop_id", "title", "n", "loaded"],
         "update_columns": ["n"], "allow_delete": True, "relationships": ["shop"]},
        *followers.GRANTS]}],
}


class Generator:
    """Requests at a set arrival rate. Latency counts from when a request was
    due, so a stalled server is not flattered by a stalled generator."""

    def __init__(self, host, secret, workers):
        self.host, self.secret = host, secret
        self.rate = 0.0
        self.due = queue.Queue(maxsize=20000)
        self.lock = threading.Lock()
        self.stop = threading.Event()
        self.reset()
        self.threads = [threading.Thread(target=self.work, daemon=True) for _ in range(workers)]
        self.threads.append(threading.Thread(target=self.schedule, daemon=True))
        for thread in self.threads:
            thread.start()

    def reset(self):
        self.latencies, self.statuses, self.wrong, self.dropped, self.started = [], {}, [], 0, time.monotonic()

    def take(self):
        """What happened since the last call."""
        with self.lock:
            out = (self.latencies, self.statuses, self.wrong[:3], len(self.wrong), self.dropped, self.due.qsize())
            self.reset()
        return out

    def schedule(self):
        next_due = time.monotonic()
        while not self.stop.is_set():
            if self.rate <= 0:
                time.sleep(0.05)
                next_due = time.monotonic()
                continue
            now = time.monotonic()
            while next_due <= now:
                try:
                    self.due.put_nowait(next_due)
                except queue.Full:
                    with self.lock:
                        self.dropped += 1
                next_due += 1 / self.rate
            time.sleep(min(next_due - now, 0.01))

    def work(self):
        connection, inserted, used = None, [], 0.0
        while not self.stop.is_set():
            try:
                due = self.due.get(timeout=0.2)
            except queue.Empty:
                continue
            method, path, body, check = self.pick(inserted)
            # As a client pool does: retire a connection before the server's
            # idle limit (10 s), so a request never races the close.
            idle = time.monotonic() - used
            if connection is not None and idle > 8:
                connection.close()
                connection = None
            reused = connection is not None
            try:
                if connection is None:
                    connection = http.client.HTTPConnection(*self.host, timeout=40)
                connection.request(method, path, body=body, headers={
                    "x-hasura-admin-secret": self.secret, "x-hasura-role": "user", "content-type": "application/json"})
                response = connection.getresponse()
                text = response.read()
                status = response.status
                if response.will_close:
                    connection.close()
                    connection = None
                used = time.monotonic()
                problem = check(status, text)
            except Exception as error:  # A refused or dropped request is data.
                status, problem = 0, f"{type(error).__name__} after {idle:.1f}s idle" if reused else f"{type(error).__name__} when new"
                if connection is not None:
                    connection.close()
                connection = None
            with self.lock:
                self.latencies.append(time.monotonic() - due)
                self.statuses[str(status)] = self.statuses.get(str(status), 0) + 1
                if problem:
                    self.wrong.append(f"{method} {path}: {status} {problem}")

    def pick(self, inserted):
        def graphql(query, key):
            def check(status, text):
                body = json.loads(text)
                return None if status == 200 and "errors" not in body and key in body["data"] else text[:200].decode(errors="replace")
            return "POST", "/v1/graphql", json.dumps({"query": query}), check

        chance, row = random.random(), random.randint(1, 20000)
        if chance < 0.35:
            return graphql(f"{{ item_by_pk(id: {row}) {{ id title shop {{ name }} }} }}", "item_by_pk")
        if chance < 0.50:
            return graphql(f"{{ item(where: {{shop_id: {{_eq: {row % 50 + 1}}}}}, order_by: {{id: asc}}, limit: 50) {{ id title n }} }}", "item")
        if chance < 0.60:
            return graphql("{ item_page(first: 20, order_by: {id: desc}) { items { id globalId } nextCursor } }", "item_page")
        if chance < 0.75:
            return ("GET", f"/api/v1/items/{row}", None,
                    lambda status, text: None if status == 200 and json.loads(text)["id"] == row else text[:200].decode(errors="replace"))
        if chance < 0.85:
            return graphql(f"mutation {{ update_item(where: {{id: {{_eq: {row}}}}}, _inc: {{n: 1}}) {{ affected_rows }} }}", "update_item")
        if chance < 0.91 or (not inserted and chance < 0.97):
            def check(status, text):
                body = json.loads(text)
                if status != 200 or "errors" in body:
                    return text[:200].decode(errors="replace")
                inserted.append(body["data"]["insert_item_one"]["id"])
            query = 'mutation { insert_item_one(object: {shop_id: %d, title: "load", loaded: true}) { id } }' % (row % 50 + 1)
            return "POST", "/v1/graphql", json.dumps({"query": query}), check
        if chance < 0.97:
            # Keeps the table the same size over a day.
            return graphql(f"mutation {{ delete_item_by_pk(id: {inserted.pop(0)}) {{ id }} }}", "delete_item_by_pk")
        # A request that is meant to be refused.
        return ("POST", "/v1/graphql", json.dumps({"query": "{ nothing { id } }"}),
                lambda status, text: None if b"errors" in text else text[:200].decode(errors="replace"))


def generate(pipe, host, secret, workers):
    generator = Generator(host, secret, workers)
    while True:
        verb, value = pipe.recv()
        if verb == "rate":
            generator.rate = value
        elif verb == "take":
            pipe.send(generator.take())
        else:
            return


class Load:
    """Generators in several processes: one Python process tops out well below
    what the server serves, and would be measured in its place."""

    def __init__(self, host, secret, processes=6, workers=24):
        context = multiprocessing.get_context("spawn")
        self.pipes, self.processes, self.total = [], [], 0.0
        for _ in range(processes):
            ours, theirs = context.Pipe()
            process = context.Process(target=generate, args=(theirs, host, secret, workers), daemon=True)
            process.start()
            self.pipes.append(ours)
            self.processes.append(process)
        self.backlog = 0
        self.window()

    @property
    def rate(self):
        return self.total

    @rate.setter
    def rate(self, value):
        self.total = value
        for pipe in self.pipes:
            pipe.send(("rate", value / len(self.pipes)))

    def window(self):
        for pipe in self.pipes:
            pipe.send(("take", None))
        parts = [pipe.recv() for pipe in self.pipes]
        seconds = max(time.monotonic() - getattr(self, "since", 0), 0.001)
        self.since = time.monotonic()
        latencies = sorted(latency for part in parts for latency in part[0])
        statuses = {}
        for part in parts:
            for status, count in part[1].items():
                statuses[status] = statuses.get(status, 0) + count
        self.backlog = sum(part[5] for part in parts)
        return {"offered": self.total, "done": len(latencies), "per_second": round(len(latencies) / seconds, 1),
                "p50_ms": round(latencies[len(latencies) // 2] * 1000, 1) if latencies else None,
                "p99_ms": round(latencies[int(len(latencies) * 0.99)] * 1000, 1) if latencies else None,
                "statuses": statuses, "wrong": [text for part in parts for text in part[2]][:3],
                "failures": sum(part[3] for part in parts), "dropped": sum(part[4] for part in parts), "backlog": self.backlog}

    def close(self):
        for pipe in self.pipes:
            pipe.send(("stop", None))
        for process in self.processes:
            process.join(timeout=10)
            process.terminate()


def main():
    arguments = argparse.ArgumentParser()
    arguments.add_argument("--out", required=True)
    arguments.add_argument("--hours", type=float, default=24)
    arguments.add_argument("--steady", type=float, default=100, help="requests per second for the soak")
    arguments.add_argument("--window", type=float, default=60)
    arguments.add_argument("--bin", default=str(BIN), help="where the server to rehearse was built")
    arguments.add_argument("--soak-only", action="store_true", help="leave out the drills before it")
    arguments = arguments.parse_args()
    out = Path(arguments.out)
    out.mkdir(parents=True, exist_ok=True)
    failures, report = [], {"host": platform.platform(), "cpus": os.cpu_count(), "steady_rate": arguments.steady, "drills": {},
                        "server_sha256": hashlib.sha256((Path(arguments.bin) / "pg-gql-server").read_bytes()).hexdigest()}

    def expect(condition, text):
        if not condition:
            failures.append(text)
            print("FAILED:", text, flush=True)

    def note(name, value):
        report["drills"][name] = value
        report["failures"] = failures
        (out / "report.json").write_text(json.dumps(report, indent=1) + "\n")
        print(name, json.dumps(value)[:600], flush=True)

    password, secret = secrets.token_hex(24), secrets.token_hex(32)
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        db = docker("run", "-d", "-p", f"127.0.0.1:{free_port()}:5432", "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + password, POSTGRES)
        scope.callback(docker, "rm", "-f", "-v", db)
        wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0, "PostgreSQL")
        database_port = port(db, 5432)

        def psql(sql, database="pggql"):
            return subprocess.run(["docker", "exec", "-i", db, "psql", "-q", "-t", "-A", "-v", "ON_ERROR_STOP=1", "-U", "pggql", "-d", database],
                                  input=sql, capture_output=True, text=True, check=True, timeout=120).stdout.strip()

        psql(SEED)
        bind("pggql", "127.0.0.1", database_port, "pggql", password)
        metadata = directory / "metadata.json"
        metadata.write_text(json.dumps(METADATA))

        def serve(database, log_name):
            listen, management = free_port(), free_port()
            path = directory / (log_name + ".metadata.json")
            path.write_text(metadata.read_text())
            with (out / log_name).open("w") as sink:
                process = subprocess.Popen([str(Path(arguments.bin) / "pg-gql-server")], stdout=sink, stderr=sink, env={
                    "PG_GQL_DB_HOST": "127.0.0.1", "PG_GQL_DB_PORT": database_port, "PG_GQL_DB_USER": "pggql",
                    "PG_GQL_DB_PASSWORD": password, "PG_GQL_DB_NAME": database, "PG_GQL_ADMIN_SECRET": secret,
                    "PG_GQL_METADATA_FILE": str(path), "PG_GQL_LISTEN_HOST": "127.0.0.1", "PG_GQL_LISTEN_PORT": listen,
                    "PG_GQL_MANAGEMENT_PORT": management, "PG_GQL_CURSOR_KEYS": "k" * 40, "PG_GQL_POOL_SIZE": "10"})
            scope.callback(process.wait, timeout=40)
            scope.callback(process.terminate)
            url = "http://127.0.0.1:" + listen
            wait(lambda: process.poll() is not None or http_ok(url + "/readyz"), "server")
            assert process.poll() is None, (out / log_name).read_text()[-3000:]
            return process, ("127.0.0.1", int(listen)), "http://127.0.0.1:" + management

        server, host, management = serve("pggql", "server.log")
        load = Load(host, secret)
        scope.callback(load.close)

        def operator(path):
            request = urllib.request.Request(management + path, headers={"x-hasura-admin-secret": secret})
            with urllib.request.urlopen(request, timeout=30) as response:
                return response.read().decode()

        def activate(turn):
            """The same answers under another revision."""
            changed = json.loads(metadata.read_text())
            for grant in changed["roles"][0]["select"]:
                if grant["collection"] == "counter":
                    grant["predicate"] = {"id": {"_gt": -turn}}
            body = {"metadata": changed, "expected": json.loads(operator("/revision"))["revision"], "allow_breaking": True}
            request = urllib.request.Request(management + "/revision", json.dumps(body).encode(),
                                             {"x-hasura-admin-secret": secret, "content-type": "application/json"})
            with urllib.request.urlopen(request, timeout=30) as response:
                return json.loads(response.read())

        def pool():
            lines = operator("/metrics").splitlines()
            return {line.split()[0].removeprefix("pg_gql_db_pool_"): float(line.split()[1]) for line in lines
                    if line.startswith("pg_gql_db_pool_") and "seconds" not in line}

        def process_use():
            rss = int(subprocess.run(["ps", "-o", "rss=", "-p", str(server.pid)], capture_output=True, text=True).stdout or 0)
            files = subprocess.run(["lsof", "-p", str(server.pid)], capture_output=True, text=True, timeout=60).stdout
            return {"rss_mb": round(rss / 1024, 1), "descriptors": max(len(files.splitlines()) - 1, 0)}

        def process_cpu():
            return float(subprocess.run(["ps", "-o", "%cpu=", "-p", str(server.pid)], capture_output=True, text=True).stdout or 0)

        def measure(label, seconds, rate):
            load.rate = rate
            load.window()
            time.sleep(seconds)
            cpu = process_cpu()
            sample = {"label": label, "at": round(time.time()), **load.window(), "cpu_percent": cpu, **process_use(), "pool": pool()}
            with (out / "windows.jsonl").open("a") as sink:
                sink.write(json.dumps(sample) + "\n")
            expect(server.poll() is None, label + ": the server exited")
            return sample

        def idle():
            load.rate = 0
            wait(lambda: load.window()["backlog"] == 0, "the backlog to drain")
            time.sleep(2)
            return pool()

        def recovers(label, limit=60):
            """Seconds until the steady rate is served cleanly again."""
            started = time.monotonic()
            while time.monotonic() - started < limit + 60:
                sample = measure(label, 5, arguments.steady)
                if not sample["failures"] and sample["backlog"] < arguments.steady and sample["p99_ms"] is not None \
                        and sample["p99_ms"] <= max(3 * baseline["p99_ms"], 250):
                    took = round(time.monotonic() - started)
                    expect(took <= limit, f"{label}: recovery took {took}s")
                    return took
            expect(False, label + ": did not recover")
            return None

        measure("warmup", 30, arguments.steady)
        baseline = measure("baseline", 60, arguments.steady)
        expect(not baseline["failures"], f"baseline has failures: {baseline['wrong']}")
        note("baseline", baseline)

        def drills():
            sustainable, rate, limited_by = arguments.steady, arguments.steady * 2, "the ramp's end"
            while rate <= 100000:
                sample = measure("capacity", 15, rate)
                if sample["failures"] or sample["per_second"] < 0.95 * rate or sample["p99_ms"] > 500:
                    limited_by = "failures" if sample["failures"] else "latency or throughput, of server or generator"
                    break
                sustainable, rate = rate, rate * 1.5
            note("capacity", {"sustainable_per_second": round(sustainable), "limited_by": limited_by,
                              "at_limit": {key: sample[key] for key in ("offered", "per_second", "p99_ms", "cpu_percent", "failures")}})
            idle()

            burst = measure("burst", 60, sustainable * 2)
            took = recovers("after-burst")
            state = idle()
            expect(state["reserved"] == 0 and state["waiting"] == 0, f"leases after burst: {state}")
            note("burst", {"rate": round(sustainable * 2), "served_per_second": burst["per_second"], "p99_ms": burst["p99_ms"],
                           "statuses": burst["statuses"], "recovery_seconds": took, "pool_after": state})

            # Slow clients: half a request each, then silence.
            slow = []
            for _ in range(200):
                with contextlib.suppress(OSError):
                    connection = socket.create_connection(host, timeout=5)
                    connection.sendall(b"POST /v1/graphql HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\n{")
                    slow.append(connection)
            during = measure("slow-clients", 45, arguments.steady)
            for connection in slow:
                connection.close()
            note("slow_clients", {"opened": len(slow), "failures": during["failures"], "wrong": during["wrong"], "p99_ms": during["p99_ms"],
                                  "statuses": during["statuses"], "recovery_seconds": recovers("after-slow")})

            docker("pause", db)
            try:
                during = measure("database-outage", 20, arguments.steady)
            finally:
                docker("unpause", db)
            took = recovers("after-outage")
            state = idle()
            expect(state["reserved"] == 0 and state["waiting"] == 0, f"leases after the outage: {state}")
            note("database_outage", {"seconds": 20, "statuses": during["statuses"], "recovery_seconds": took, "pool_after": state})

            psql("ALTER TABLE item ADD COLUMN added int")
            added = measure("drift-additive", 15, arguments.steady)
            additive = json.loads(operator("/revision"))["drift"]
            psql("ALTER TABLE item RENAME COLUMN title TO renamed")
            broken = measure("drift-breaking", 10, arguments.steady)
            breaking = json.loads(operator("/revision"))["drift"]
            psql("ALTER TABLE item RENAME COLUMN renamed TO title; ALTER TABLE item DROP COLUMN added")
            took = recovers("after-drift")
            expect(not added["failures"] and additive == "additive", f"an added column: {additive} {added['wrong']}")
            expect(breaking == "breaking" and "0" not in broken["statuses"], f"a renamed column: {breaking} {broken['statuses']}")
            note("schema_drift", {"additive": additive, "breaking": breaking, "statuses_while_broken": broken["statuses"], "recovery_seconds": took})

            idle()
            psql("CREATE DATABASE restored")
            subprocess.run(["docker", "exec", db, "sh", "-c", "pg_dump -U pggql -Fc pggql > /tmp/backup && pg_restore -U pggql --exit-on-error -d restored /tmp/backup"],
                           check=True, capture_output=True, timeout=300)
            digest = "SELECT count(*) || ':' || md5(string_agg(i::text, ',' ORDER BY i.id)) FROM item i"
            same_rows = psql(digest) == psql(digest, "restored")
            copy, other, _ = serve("restored", "restored.log")

            def answer(address, path):
                request = urllib.request.Request(f"http://{address[0]}:{address[1]}{path}", headers={"x-hasura-admin-secret": secret, "x-hasura-role": "user"})
                with urllib.request.urlopen(request, timeout=30) as response:
                    return response.read()

            present = psql("SELECT id FROM item ORDER BY random() LIMIT 200").split()
            same_answers = all(answer(host, f"/api/v1/items/{row}") == answer(other, f"/api/v1/items/{row}") for row in present)
            copy.terminate()
            copy.wait(timeout=40)
            expect(same_rows and same_answers, "the restored database differs")
            note("restore", {"rows_equal": same_rows, "answers_equal": same_answers})

        if not arguments.soak_only:
            drills()

        # The soak itself.
        told = followers.Followers(host, secret, psql)
        length = arguments.hours * 3600
        windows, begins, ends = [], time.monotonic(), time.monotonic() + length
        restarts, changes = [length / 3, length * 2 / 3], [length * n / 10 for n in range(1, 10)]
        heard = {"updates": 0, "written": 0, "unwritten": 0, "refused": 0, "slowest_seconds": 0, "restarts": [], "revisions": 0}

        def hear(label):
            found = told.check()
            expect(not found["count"], f"{label}: subscribers {found['wrong']}")
            for key in ("updates", "written", "unwritten", "refused"):
                heard[key] += found[key]
            heard["subscriptions"] = found["subscriptions"]
            heard["slowest_seconds"] = max(heard["slowest_seconds"], found["caught_up_seconds"])

        hear("soak start")
        while time.monotonic() < ends:
            if changes and time.monotonic() - begins >= changes[0]:
                changes.pop(0)
                heard["revisions"] += 1
                activate(heard["revisions"])
            if restarts and time.monotonic() - begins >= restarts[0]:
                restarts.pop(0)
                docker("restart", db)
                heard["restarts"].append(recovers("database-restart"))
                hear("after a restart")
            windows.append(measure("soak", min(arguments.window, max(ends - time.monotonic(), 1)), arguments.steady))
            latest = windows[-1]
            expect(not latest["failures"], f"soak window {len(windows)}: {latest['failures']} failures, {latest['wrong']}")
            hear(f"soak window {len(windows)}")
            expect(latest["pool"]["capacity"] == baseline["pool"]["capacity"], "pool capacity changed")
            if len(windows) % max(int(900 / arguments.window), 1) == 0:
                note("soak_progress", {"hours": round(len(windows) * arguments.window / 3600, 2), "rss_mb": latest["rss_mb"],
                                       "p99_ms": latest["p99_ms"], "descriptors": latest["descriptors"]})
            if len(failures) > 50:
                break
        state = idle()
        # Growth after warm-up: the last tenth of the windows against the first.
        tenth = max(len(windows) // 10, 1)
        def mean(part, key):
            return sum(w[key] for w in part) / len(part)
        first, last = windows[:tenth], windows[-tenth:]
        growth = mean(last, "rss_mb") - mean(first, "rss_mb")
        expect(growth <= 20, f"resident memory grew {growth:.1f} MB over the soak")
        expect(mean(last, "descriptors") - mean(first, "descriptors") <= 5, "file descriptors accumulate")
        expect(mean(last, "p99_ms") <= max(2 * mean(first, "p99_ms"), 100), "latency drifted upwards")
        expect(state["reserved"] == 0 and state["waiting"] == 0, f"leases at the end: {state}")
        note("soak", {"hours": arguments.hours, "windows": len(windows), "requests": sum(w["done"] for w in windows),
                      "rss_mb_first": round(mean(first, "rss_mb"), 1), "rss_mb_last": round(mean(last, "rss_mb"), 1),
                      "rss_mb_peak": max(w["rss_mb"] for w in windows), "descriptors_peak": max(w["descriptors"] for w in windows),
                      "p99_ms_first": round(mean(first, "p99_ms"), 1), "p99_ms_last": round(mean(last, "p99_ms"), 1), "pool_after": state, "subscribers": heard})
        report["passed"] = not failures
        report["failures"] = failures
        (out / "report.json").write_text(json.dumps(report, indent=1) + "\n")
    print("rehearsal passed" if not failures else f"rehearsal FAILED: {len(failures)}", flush=True)
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
