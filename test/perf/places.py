"""Location queries under load: what is near, in an area, and nearest, as a person
who sees the open places and their own.

    zig build -Doptimize=ReleaseSafe && python3 test/perf/places.py OUT.json

Beside Hasura v2 and the same SQL written by hand. v2 cannot sort by distance, so
"nearest" has only the SQL. compare.py runs these too, against another build. Read
as baseline.py is.
"""
import json
import os
from pathlib import Path
import platform
import random
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
for place in ("test", "test/perf", "test/replay"):
    sys.path.insert(0, str(ROOT / place))
import baseline  # noqa: E402
import replay  # noqa: E402

IMAGE = "postgis/postgis@sha256:44126d872ac91993766c341e369c539e8196614321765d36a6f1bab0419a5fa5"
PLACES, OWNERS = 200000, 2000
SECONDS = int(os.environ.get("BASELINE_SECONDS", "15"))
# A tenth is hidden from all but its owner. Half stand in one city, as people do.
SEED = f"""
CREATE EXTENSION IF NOT EXISTS postgis;
CREATE TABLE place (id integer PRIMARY KEY, owner_id text NOT NULL, name text NOT NULL, open boolean NOT NULL,
  spot geography(Point, 4326) NOT NULL, loc geometry(Point, 4326) NOT NULL);
SELECT setseed(0.5);
INSERT INTO place SELECT n, 'p' || 1 + n % {OWNERS}, 'Place ' || n, n % 10 <> 0, p::geography, p FROM (
  SELECT n, ST_SetSRID(CASE WHEN n % 2 = 0 THEN ST_MakePoint(77.4 + random() * 0.4, 12.8 + random() * 0.4)
    ELSE ST_MakePoint(70 + random() * 18, 8 + random() * 22) END, 4326) p FROM generate_series(1, {PLACES}) n) made;
CREATE INDEX ON place USING gist (spot);
CREATE INDEX ON place USING gist (loc);
VACUUM ANALYZE;
"""
COLUMNS = ["id", "owner_id", "name", "open", "spot", "loc"]
METADATA = {"version": 1, "tables": ["place"], "extensions": [{"name": "postgis"}], "roles": [{"name": "user", "select": [
    {"collection": "place", "columns": COLUMNS, "predicate": {"_or": [{"open": {"_eq": True}}, {"owner_id": {"_eq": {"session": "x-hasura-user-id"}}}]}}]}]}
SEEN = "(open OR owner_id = :'me')"
POINT = "ST_SetSRID(ST_MakePoint(:x, :y), 4326)"


def here(r):
    return round(77.45 + r.random() * 0.3, 5), round(12.85 + r.random() * 0.3, 5)


def spot(at):
    return {"type": "Point", "coordinates": list(at)}


def box(at):
    x, y = at
    return {"type": "Polygon", "coordinates": [[[x, y], [x + 0.01, y], [x + 0.01, y + 0.01], [x, y + 0.01], [x, y]]]}


# title: (requests per second, document, variables from a point, the SQL by hand, whether v2 can)
LOADS = {
    "Within 500 m": (100, "query($at: geography!) { place(where: {spot: {_st_d_within: {distance: 500, from: $at}}}, order_by: {id: asc}, limit: 50) { id name spot } }",
                     spot, f"SELECT id, name, ST_AsGeoJSON(spot, 15, 4)::json AS spot FROM place WHERE ST_DWithin(spot, {POINT}::geography, 500) AND {SEEN} ORDER BY id LIMIT 50", True),
    "In an area": (100, "query($at: geometry!) { place(where: {loc: {_st_within: $at}}, order_by: {id: asc}, limit: 50) { id name loc } }",
                   box, f"SELECT id, name, ST_AsGeoJSON(loc, 15, 4)::json AS loc FROM place WHERE ST_Within(loc, ST_MakeEnvelope(:x, :y, :x + 0.01, :y + 0.01, 4326)) AND {SEEN} ORDER BY id LIMIT 50", True),
    "Nearest 10": (100, "query($at: geography!) { place(order_by: {spot_distance: {to: $at}}, limit: 10) { id name spot_distance(to: $at) } }",
                   spot, f"SELECT id, name, spot <-> {POINT}::geography AS spot_distance FROM place WHERE {SEEN} ORDER BY spot <-> {POINT}::geography LIMIT 10", False),
    "Nearest 10 on a map": (100, "query($at: geometry!) { place(order_by: {loc_distance: {to: $at}}, limit: 10) { id name loc_distance(to: $at) } }",
                            spot, f"SELECT id, name, loc <-> {POINT} AS loc_distance FROM place WHERE {SEEN} ORDER BY loc <-> {POINT} LIMIT 10", False),
    # As a page asks: the tie-break after a distance must not cost its index.
    "Nearest 10, ties by id": (100, "query($at: geography!) { place(order_by: [{spot_distance: {to: $at}}, {id: asc}], limit: 10) { id name spot_distance(to: $at) } }",
                               spot, f"SELECT id, name, spot <-> {POINT}::geography AS spot_distance FROM place WHERE {SEEN} ORDER BY spot <-> {POINT}::geography LIMIT 10", False),
    "Nearest 10 within 2 km": (100, "query($at: geography!) { place(where: {spot_distance: {to: $at, _lte: 2000}}, order_by: {spot_distance: {to: $at}}, limit: 10) { id name spot_distance(to: $at) } }",
                               spot, f"SELECT id, name, spot <-> {POINT}::geography AS spot_distance FROM place WHERE ST_DWithin(spot, {POINT}::geography, 2000, false) AND {SEEN} ORDER BY spot <-> {POINT}::geography LIMIT 10", False),
}
PLAIN = baseline.Client


class Place(PLAIN):
    """A connection that asks as somebody else, somewhere else, each time."""
    load = None

    def request(self, seed):
        rng = random.Random(seed)
        self.headers["x-hasura-user-id"] = f"p{rng.randrange(1, OWNERS + 1)}"
        _, document, variables, _, _ = LOADS[self.load]
        return super().request(json.dumps({"query": document, "variables": {"at": variables(here(rng))}}).encode())


def by_hand(psql, title, me, at):
    """The rows of the SQL written by hand, as JSON."""
    text = LOADS[title][3].replace(":'me'", f"'{me}'")
    text = re.sub(r":x\b", str(at[0]), re.sub(r":y\b", str(at[1]), text))
    return json.loads(psql(f"SELECT coalesce(json_agg(t), '[]') FROM ({text}) t"))


def check(psql, client, title):
    """What is about to be timed is the right answer, for a few people and places."""
    Place.load = title  # of the class: `compare.py` and `baseline.paced` set it there
    for seed in range(5):
        rng = random.Random(seed)
        me, at = f"p{rng.randrange(1, OWNERS + 1)}", here(rng)
        found, expected = json.loads(client.request(seed))["data"]["place"], by_hand(psql, title, me, at)
        assert expected and [row["id"] for row in found] == [row["id"] for row in expected], (title, seed, found[:3], expected[:3])


def sql(database, title, name, key, count=None, rate=None, seconds=None):
    """The SQL by hand through pgbench, in a container of its own so that only
    PostgreSQL's work is counted as the database's. Latencies, in ms."""
    json_text = f"SELECT coalesce(json_agg(t), '[]') FROM ({LOADS[title][3]}) t;"
    script = ("\\set n random(1, %d)\n\\set x 77.45 + random(0, 30000) / 100000.0\n\\set y 12.85 + random(0, 30000) / 100000.0\n" % OWNERS
              + json_text.replace(":'me'", "'p' || :n") + "\n")
    pace = f"-R {rate} -T {seconds} -c {baseline.CONNECTIONS} -j 4" if rate else f"-t {count}"
    text = subprocess.run(["docker", "run", "--rm", "-i", "--network", "container:" + database, "-e", "PGPASSWORD=" + key, "--entrypoint", "sh", IMAGE, "-c",
                           f"cat > /tmp/s.sql; cd /tmp; pgbench -n -M prepared -h 127.0.0.1 -U pggql -f s.sql {pace} -l --log-prefix=took {name} >&2 && cat took.*"],
                          input=script, text=True, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=600).stdout
    return [int(line.split()[2]) / 1000 for line in text.splitlines()]


def main():
    report = {"system": platform.platform(), "cpus": os.cpu_count(), "load_before": os.getloadavg(), "seconds": SECONDS, "loads": {}, "fastest": {}, "live": {}}
    replay.POSTGRES = IMAGE

    def configure(_, admin):
        admin({"type": "pg_track_table", "args": {"source": "default", "table": "place"}})
        admin({"type": "pg_create_select_permission", "args": {"source": "default", "table": "place", "role": "user", "permission": {
            "columns": COLUMNS, "filter": {"_or": [{"open": {"_eq": True}}, {"owner_id": {"_eq": "X-Hasura-User-Id"}}]}}}})

    def observe(urls, key, psql):
        ports = {engine: url.rsplit(":", 1)[1] for engine, url in urls.items()}
        headers = {"Content-Type": "application/json", "x-hasura-admin-secret": key, "x-hasura-role": "user"}
        database = baseline.docker("ps", "-q", "--filter", "ancestor=" + IMAGE)
        hasura = baseline.docker("ps", "-q", "--filter", "ancestor=" + replay.HASURA)
        ours = subprocess.check_output(["pgrep", "-f", "zig-out/bin/pg-gql-server"], text=True).split()[0]

        def usage(engine):
            cpu, rss = (baseline.container_cpu(hasura), baseline.container_rss_mb(hasura)) if engine == "hge" else baseline.process_usage(ours)
            return cpu, baseline.container_cpu(database), rss
        baseline.Client, baseline.body_of = Place, lambda _, rng: rng.getrandbits(48)
        for title, (rate, _, _, _, both) in LOADS.items():
            Place.load = title
            entry = report["loads"][title] = {"rate": rate}
            sql(database, title, "zig", key, count=200)  # warm up
            before = baseline.container_cpu(database)
            took = sql(database, title, "zig", key, rate=rate, seconds=SECONDS)
            entry["sql"] = {**baseline.percentiles(took), "db_cpu_ms": round((baseline.container_cpu(database) - before) * 1000 / len(took), 2)}
            print(title, "sql", json.dumps(entry["sql"]), flush=True)
            for engine in ports if both else ("zig",):
                check(lambda text: psql(engine, text, "-tA"), Place(ports[engine], dict(headers)), title)
                baseline.paced(ports[engine], dict(headers), title, rate, 3)  # warm up
                before = usage(engine)
                result = entry[engine] = baseline.paced(ports[engine], dict(headers), title, rate, SECONDS)
                after = usage(engine)
                result.update(engine_cpu_ms=round((after[0] - before[0]) * 1000 / result["n"], 2),
                              db_cpu_ms=round((after[1] - before[1]) * 1000 / result["n"], 2), engine_rss_mb=after[2])
                print(title, engine, json.dumps(result), flush=True)

    replay.run_engines([], METADATA, SEED, configure, observe=observe, server={"PG_GQL_POOL_SIZE": "16"},
                       hasura={"HASURA_GRAPHQL_PG_CONNECTIONS": "16", "HASURA_GRAPHQL_ENABLED_LOG_TYPES": "startup"})
    Path(sys.argv[1]).write_text(json.dumps(report, indent=1) + "\n")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main()
