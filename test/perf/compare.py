"""Is this build slower than another? The gate of performance.yml.

    python3 test/perf/compare.py BASE HEAD [--report report.md]

BASE and HEAD are checkouts, each built with `zig build -Doptimize=ReleaseSafe`;
this one needs `npm ci` in examples/photos/web. Both servers answer the operations
of examples/photos, the location queries of places.py and the other uses of uses.py,
on one PostgreSQL, a database each, taking turns. What looks slower is measured again, and fails only if
it is slower again (exit code 3). What BASE cannot answer yet is held to the
database's cost of the same SQL written by hand.

Machines differ and hosted ones are shared, so nothing is held to a fixed figure.
"""
import argparse
import contextlib
import json
import os
from pathlib import Path
import secrets
import statistics
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/perf"))
import baseline  # noqa: E402
import bind as binding  # noqa: E402
import photos  # noqa: E402
import places  # noqa: E402
import uses  # noqa: E402
from replay import POSTGRES, docker, free_port, http_ok, port, wait  # noqa: E402

ROUNDS = 5
REST = 20  # seconds after which the server has given back what it can
SECONDS = 1.5  # of each operation, in each round
FASTEST = ("Own profile, by key", "Feed page")
# measure: (how much worse fails, as a share; and at least by; more is worse)
LIMITS = {
    "statements": (0.0, 0.5, True),
    "p50 ms": (0.20, 0.2, True),
    "engine CPU ms": (0.20, 0.05, True),
    "database CPU ms": (0.20, 0.1, True),
    # Reading the value from JSON and holding the answer to its size cost 0.1 to 0.2.
    "database CPU ms, base is SQL by hand": (0.50, 0.3, True),
    "requests/s": (0.20, 50, False),
    "peak memory MB": (0.35, 15, True),
    "memory at rest MB": (0.20, 5, True),
}


def worse(measure, pairs):
    """Slower in the middle round by more than the limit, and in all rounds but one."""
    share, least, more = LIMITS[measure]
    sign = 1 if more else -1
    by = [sign * (head - base) for base, head in pairs]
    over = [d > max(least, share * base) for d, (base, _) in zip(by, pairs)]
    return sum(over) * 2 > len(pairs) and sum(d > 0 for d in by) >= len(pairs) - 1


class Photos:
    title, image, client, loads, fastest = "photos", POSTGRES, photos.Person, photos.LOADS, FASTEST
    seed = (photos.photos_test.PHOTOS / "migrations/0001_photos.sql").read_text() + photos.SEED

    @staticmethod
    def metadata(tree, _):
        return tree / "examples/photos/project/metadata.json"


class Places:
    title, image, client, loads, fastest, seed = "places", places.IMAGE, places.Place, places.LOADS, (), places.SEED
    check = staticmethod(places.check)

    @staticmethod
    def metadata(tree, directory):
        kept = dict(places.METADATA)
        if not (tree / "src/schema/extension.zig").exists():
            del kept["extensions"]
        path = Path(directory) / f"places-{len(list(Path(directory).iterdir()))}.json"
        path.write_text(json.dumps(kept))
        return path


class Side:
    """One checkout's server, with a database of its own."""

    def __init__(self, scope, name, tree, load, directory, database, key, psql):
        self.name, self.psql, self.database, self.load = name, psql, database, load
        # Copies of one database: an HNSW index built twice is two indexes, 14% apart.
        if psql("pggql", "SELECT count(*) FROM pg_database WHERE datname = 'seeded'") == "0":
            psql("pggql", "CREATE DATABASE seeded")
            psql("seeded", load.seed)
            psql("seeded", "CREATE EXTENSION pg_stat_statements")
        psql("pggql", f"CREATE DATABASE {name} TEMPLATE seeded")
        binding.ROOT = tree  # set up by its own command
        extra, project = {}, tree / "test/fixtures/project.json"
        if hasattr(load, "environment"):
            extra = load.environment(scope, key)
        if hasattr(load, "project"):
            project = Path(directory) / f"project-{name}.json"
            project.write_text(json.dumps(load.project))
            extra["PG_GQL_TENANCY_PATH"] = str(project)
        binding.bind(name, "127.0.0.1", port(database, 5432), "pggql", key, project)
        self.port = free_port()
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        log = Path(directory) / f"log-{load.title}-{name}"
        self.process = subprocess.Popen([str(tree / "zig-out/bin/pg-gql-server")], stdout=subprocess.DEVNULL, stderr=open(log, "w"), env=dict(
            clean, PG_GQL_DB_PORT=port(database, 5432), PG_GQL_DB_PASSWORD=key, PG_GQL_DB_NAME=name, PG_GQL_ADMIN_SECRET=key,
            PG_GQL_METADATA_FILE=str(self.metadata(tree, directory)), PG_GQL_POOL_SIZE="16",
            PG_GQL_LISTEN_HOST="127.0.0.1", PG_GQL_LISTEN_PORT=self.port, **extra))
        scope.callback(self.process.wait, timeout=10)
        scope.callback(self.process.terminate)
        wait(lambda: self.process.poll() is not None or http_ok(f"http://127.0.0.1:{self.port}/readyz"), f"{name} startup")
        assert self.process.poll() is None, log.read_text()
        self.headers = {"Content-Type": "application/json", "x-hasura-admin-secret": key, "x-hasura-role": "user", "x-hasura-user-id": "p1"}
        self.client = load.client(self.port, self.headers)

    def metadata(self, tree, directory):
        if hasattr(self.load, "metadata"):
            return self.load.metadata(tree, directory)
        path = Path(directory) / f"metadata-{self.name}.json"
        path.write_text(json.dumps(self.load.described))
        return path

    def can(self, title):
        self.load.client.load = title
        try:
            self.client.request(1)
            return True
        except RuntimeError as error:
            if any(words in str(error) for words in ("not found in type", "has no argument", "UnknownOutputField", "InvalidFieldArgument")):
                return False  # it does not have the field yet
            raise

    def statements(self):
        return int(self.psql(self.name, "SELECT coalesce(sum(calls), 0) FROM pg_stat_statements s JOIN pg_database d ON d.oid = dbid "
                             "WHERE datname = current_database() AND query NOT LIKE '%pg_stat_statements%'"))

    def ask(self, title, count, seed):
        """`count` requests, one after another: what each took and cost."""
        self.load.client.load = title
        statements, engine, database = self.statements(), baseline.process_usage(self.process.pid)[0], baseline.container_cpu(self.database)
        took = []
        for n in range(count):
            began = time.perf_counter()
            self.client.request(seed * 10**6 + n)
            took.append((time.perf_counter() - began) * 1000)
        engine = baseline.process_usage(self.process.pid)[0] - engine
        database = baseline.container_cpu(self.database) - database
        found = {"p50 ms": statistics.median(took), "database CPU ms": database * 1000 / count,
                 "statements": round((self.statements() - statements) / count, 2)}
        if count >= 50:  # the system counts it in steps of 10 ms
            found["engine CPU ms"] = engine * 1000 / count
        return found

    def peak(self):
        status = Path(f"/proc/{self.process.pid}/status").read_text()
        return round(int(status.partition("VmHWM:")[2].split()[0]) / 1024, 1)


def measure(sides, documents, chosen, offset):
    """{(operation, measure): [(base, head) for each round]}"""
    found = {}
    counts = {}
    load = sides[0].load
    for title in chosen:
        for side in sides:  # warm up, and see how many fit
            side.ask(title, 5, 999)
            counts[title] = max(5, min(1000, int(SECONDS * 1000 / side.ask(title, 5, 998)["p50 ms"])), counts.get(title, 0))
    for turn in range(ROUNDS):
        order = sides if turn % 2 == 0 else sides[::-1]
        for title in chosen:
            results = {side.name: side.ask(title, counts[title], offset + turn) for side in order}
            if title in load.fastest:
                for side in order:
                    rate, failed = photos.fastest(side.port, side.headers, documents, title, offset + turn, 3)
                    assert not failed, (title, side.name, failed)
                    results[side.name]["requests/s"] = rate
            for name in results["head"]:
                found.setdefault((title, name), []).append((results["base"][name], results["head"][name]))
        for side in order:
            assert side.process.poll() is None, side.name
    found[f"All of {load.title}", "peak memory MB"] = [tuple(side.peak() for side in sides)]
    time.sleep(REST)
    found[f"All of {load.title}", "memory at rest MB"] = [tuple(baseline.process_usage(side.process.pid)[1] for side in sides)]
    return found


def beside_sql(side, key, chosen, offset):
    """As `measure`, for what the base has not got: against the SQL by hand."""
    found = {}
    for title in chosen:
        side.ask(title, 5, 999)
        fit = max(5, min(500, int(SECONDS * 1000 / side.ask(title, 5, 998)["p50 ms"])))
        for turn in range(ROUNDS):
            before = baseline.container_cpu(side.database)
            count = len(places.sql(side.database, title, side.name, key, count=500))
            hand = (baseline.container_cpu(side.database) - before) * 1000 / count
            found.setdefault((title, "database CPU ms, base is SQL by hand"), []).append((hand, side.ask(title, fit, offset + turn)["database CPU ms"]))
    return found


def database(scope, load):
    """A PostgreSQL for the load, a way to ask it, and its password."""
    key = secrets.token_hex(32)
    started = docker("run", "-d", "-p", f"127.0.0.1:{free_port()}:5432", "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + key,
                      "--shm-size=256m", load.image, "-c", "shared_preload_libraries=pg_stat_statements", "-c", "shared_buffers=512MB",
                      "-c", "autovacuum=off", "-c", "checkpoint_timeout=1h", "-c", "max_wal_size=8GB")
    scope.callback(docker, "rm", "-f", "-v", started)
    wait(lambda: subprocess.run(["docker", "exec", started, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0, "database startup")

    def psql(name, sql):
        return subprocess.run(["docker", "exec", "-i", started, "psql", "-qtA", "-v", "ON_ERROR_STOP=1", "-U", "pggql", "-d", name],
                              input=sql, text=True, check=True, stdout=subprocess.PIPE, timeout=300).stdout.strip()
    return started, psql, key


def compare(load, given, documents, directory):
    """What was found, what looked slower, and what was slower again."""
    with contextlib.ExitStack() as scope:
        running, psql, key = database(scope, load)
        base, head = sides = [Side(scope, name, tree, load, directory, running, key, psql) for name, tree in (("base", given.base), ("head", given.head))]
        assert all(head.can(title) for title in load.loads)
        if hasattr(load, "check"):
            for title in load.loads:
                load.check(lambda sql: psql("head", sql), head.client, title)
        shared = [title for title in load.loads if base.can(title)]
        alone = [title for title in load.loads if title not in shared]
        assert not alone or load is Places, alone
        once = lambda titles, offset: {**measure(sides, documents, [t for t in shared if t in titles], offset),
                                       **beside_sql(head, key, [t for t in alone if t in titles], offset)}
        found = once(load.loads, 1)
        suspects = {at for at, pairs in found.items() if worse(at[1], pairs)}
        failed = set()
        if suspects:
            print("again:", sorted(suspects), flush=True)
            again = once([t for t in load.loads if any(t == title for title, _ in suspects)] or load.loads, 101)
            failed = {at for at in suspects if worse(at[1], again[at])}
    return found, suspects, failed


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("base", type=lambda p: Path(p).resolve())
    parser.add_argument("head", type=lambda p: Path(p).resolve())
    parser.add_argument("--report", type=Path)
    given = parser.parse_args()
    documents = json.loads(subprocess.run(["node", "--experimental-strip-types", "--input-type=module", "-e", photos.photos_test.DOCUMENTS],
                                          cwd=photos.photos_test.PHOTOS / "web", check=True, capture_output=True, text=True).stdout)
    photos.Person.documents = documents
    found, suspects, failed = {}, set(), set()
    with tempfile.TemporaryDirectory() as directory:
        for load in (Photos, Places, uses.Documents, uses.Tenants):
            one = compare(load, given, documents, directory)
            found |= one[0]
            suspects |= one[1]
            failed |= one[2]

    middle = lambda pairs, side: statistics.median(pair[side] for pair in pairs)
    lines = ["| Operation | Measure | Base | This | Change | |", "|---|---|---:|---:|---:|---|"]
    for at, pairs in found.items():
        base, head = middle(pairs, 0), middle(pairs, 1)
        verdict = "**slower**" if at in failed else "not confirmed" if at in suspects else ""
        change = f"{(head / base - 1) * 100:+.0f}%" if base else "–"
        lines.append(f"| {at[0]} | {at[1]} | {base:.2f} | {head:.2f} | {change} | {verdict} |")
    summary = f"Slower than its base in {len(failed)}." if failed else "Not slower than its base."
    text = f"{summary} The middle of {ROUNDS} rounds, taking turns on one machine.\n\n" + "\n".join(lines) + "\n"
    print(text)
    if given.report:
        given.report.write_text(text)
    sys.exit(3 if failed else 0)


if __name__ == "__main__":
    main()
