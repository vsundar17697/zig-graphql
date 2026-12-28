"""What PostgreSQL extensions add to columns: distances, ranks and filters of
PostGIS, pgvector, text search and pg_trgm. Every answer is compared with SQL
written by hand, the plan must use the extension's own index, and callers try to
learn a value they may not read from its distance.

    zig build && python3 test/types/extensions_e2e.py
"""
import contextlib
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tempfile
import time
import urllib.parse
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
sys.path.insert(0, str(ROOT / "test/http"))
from replay import bind, docker, free_port, http_ok, port, post, wait  # noqa: E402
from subscriptions_e2e import client  # noqa: E402

BIN = ROOT / "zig-out/bin/pg-gql-server"
# Both by digest: PostGIS 3.4 (amd64 only) and pgvector 0.8, each on PostgreSQL 16.
POSTGIS = "postgis/postgis@sha256:44126d872ac91993766c341e369c539e8196614321765d36a6f1bab0419a5fa5"
PGVECTOR = "pgvector/pgvector@sha256:e6d8e5e37ceb25639628e11ca011b90ff6f2b7beb9c2698b2575f3b0038a4c30"

PLACES = """
CREATE EXTENSION IF NOT EXISTS postgis;
CREATE TABLE city (id int PRIMARY KEY, name text NOT NULL, centre geometry(Point, 4326) NOT NULL);
CREATE TABLE place (id int PRIMARY KEY, owner text NOT NULL, name text NOT NULL, city_id int REFERENCES city, spot geography(Point, 4326), loc geometry(Point, 4326),
  hidden geometry(Point, 4326), hidden_distance text NOT NULL DEFAULT 'my own');
INSERT INTO city SELECT i, 'city ' || i, ST_SetSRID(ST_MakePoint(i * 10, i), 4326) FROM generate_series(1, 5) i;
SELECT setseed(0.5);
INSERT INTO place SELECT i, 'u' || i % 3, 'place ' || i, 1 + i % 5, p::geography, p, p
  FROM generate_series(1, 20000) i, LATERAL (SELECT ST_SetSRID(ST_MakePoint(random() * 100 - 50 + i * 0, random() * 80 - 40), 4326) p) q;
INSERT INTO place (id, owner, name) VALUES (0, 'u1', 'nowhere');
CREATE INDEX ON place USING gist (loc);
CREATE INDEX ON place USING gist (spot);
-- Ten at one spot, so that a distance alone does not say which comes next.
INSERT INTO place (id, owner, name, spot, loc) SELECT i, 'u1', 'tower', p::geography, p FROM generate_series(30001, 30010) i, LATERAL (SELECT ST_SetSRID(ST_MakePoint(3.26, 7.5), 4326) p) q;
CREATE TABLE district (id int PRIMARY KEY, outline geometry(Polygon, 4326), land geography(Polygon, 4326), road geography(LineString, 4326));
INSERT INTO district SELECT i, p, p::geography, ST_ExteriorRing(p)::geography FROM generate_series(1, 5) i,
  LATERAL (SELECT ST_Buffer(ST_SetSRID(ST_MakePoint(i * 10, i), 4326), i / 3.0, 32) p) q;
INSERT INTO district (id) VALUES (6);
CREATE TABLE unindexed (id int PRIMARY KEY, loc geometry(Point, 4326));
INSERT INTO unindexed SELECT i, ST_SetSRID(ST_MakePoint(1, 1), 4326) FROM generate_series(1, 2000) i;
CREATE FUNCTION public.bearing(geometry, geometry) RETURNS double precision LANGUAGE sql IMMUTABLE AS 'SELECT ST_Azimuth($1, $2)';
CREATE FUNCTION public.shaky(geometry, geometry) RETURNS double precision LANGUAGE sql VOLATILE AS 'SELECT random()';
ANALYZE;
"""

# The extension is not on the search path, as managed databases often have it.
DOCUMENTS = """
CREATE SCHEMA extensions;
CREATE EXTENSION vector SCHEMA extensions;
CREATE EXTENSION pg_trgm SCHEMA extensions;
CREATE TABLE document (id int PRIMARY KEY, owner text NOT NULL, title text NOT NULL, note text, body tsvector, embedding extensions.vector(3));
SELECT setseed(0.5);
INSERT INTO document SELECT i, 'u' || i % 3, (ARRAY['river', 'mountain', 'harbour', 'forest'])[1 + i % 4] || ' report ' || i, 'n',
  to_tsvector('english', (ARRAY['the cat sat on the mat', 'a dog and a cat', 'dogs bark at night', 'quiet water'])[1 + i % 4]),
  ARRAY[random(), random(), random()]::extensions.vector FROM generate_series(1, 5000) i;
INSERT INTO document (id, owner, title) VALUES (0, 'u1', 'empty');
CREATE INDEX ON document USING hnsw (embedding extensions.vector_cosine_ops);
CREATE INDEX ON document USING gin (body);
CREATE INDEX ON document USING gin (title extensions.gin_trgm_ops);
ANALYZE;
"""

HERE = {"type": "Point", "coordinates": [3.25, 7.5]}
SQL_HERE = "ST_SetSRID(ST_MakePoint(3.25, 7.5), 4326)"
OWN = {"owner": {"_eq": {"session": "x-hasura-user-id"}}}


def main():
    password, admin = secrets.token_hex(24), secrets.token_hex(32)
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)

        def database(image, ddl):
            container = docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + password, image,
                               "-c", "log_statement=all", "-c", "log_min_duration_statement=-1")
            scope.callback(docker, "rm", "-f", "-v", container)
            wait(lambda: subprocess.run(["docker", "exec", container, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0, "PostgreSQL")

            def psql(sql):
                done = subprocess.run(["docker", "exec", "-i", container, "psql", "-qtA", "-v", "ON_ERROR_STOP=1", "-h", "127.0.0.1", "-U", "pggql", "-d", "pggql"],
                                      input=sql, capture_output=True, text=True, timeout=120)
                assert done.returncode == 0, (sql[:300], done.stderr)
                return done.stdout.strip()

            psql(ddl)
            bind("pggql", "127.0.0.1", port(container, 5432), "pggql", password)
            return container, psql

        def start(container, metadata, **extra):
            listen = free_port()
            path, log = directory / f"metadata-{listen}.json", directory / f"log-{listen}"
            path.write_text(json.dumps(dict({"version": 1}, **metadata)))
            with log.open("w") as sink:
                process = subprocess.Popen([str(BIN)], stdout=sink, stderr=sink, env=dict({
                    "PATH": os.environ["PATH"], "PG_GQL_DB_HOST": "127.0.0.1", "PG_GQL_DB_PORT": port(container, 5432), "PG_GQL_DB_USER": "pggql", "PG_GQL_DB_NAME": "pggql",
                    "PG_GQL_DB_PASSWORD": password, "PG_GQL_LISTEN_HOST": "127.0.0.1", "PG_GQL_LISTEN_PORT": listen, "PG_GQL_ADMIN_SECRET": admin,
                    "PG_GQL_CURSOR_KEYS": "k" * 40, "PG_GQL_POOL_SIZE": "2", "PG_GQL_SUBSCRIPTION_INTERVAL_MS": "200", "PG_GQL_METADATA_FILE": str(path)}, **extra))
            scope.callback(process.wait, timeout=10)
            scope.callback(process.terminate)
            wait(lambda: process.poll() is not None or http_ok(f"http://127.0.0.1:{listen}/readyz"), "server")
            return process, listen, log

        def serve(container, metadata):
            process, listen, log = start(container, metadata)
            assert process.poll() is None, log.read_text()
            return listen

        def refused(container, metadata, error, about):
            process, _, log = start(container, metadata)
            text = log.read_text()
            assert process.poll() is not None and error in text and about in text, (error, about, text)

        def ask(listen, query, variables=None, role=None, user=None):
            headers = {"x-hasura-admin-secret": admin}
            if role:
                headers |= {"x-hasura-role": role, "x-hasura-user-id": user or "u1"}
            return post(f"http://127.0.0.1:{listen}/v1/graphql", {"query": query, "variables": variables or {}}, headers)["body"]

        def data(*args, **who):
            answer = ask(*args, **who)
            assert "errors" not in answer, answer
            return answer["data"]

        def error(*args, **who):
            answer = ask(*args, **who)
            assert "errors" in answer and not answer.get("data"), answer
            return json.dumps(answer["errors"])

        def names(field, *args, **who):
            found = error(*args, **who)
            assert field in found, found

        def close(found, expected):
            assert len(found) == len(expected) and found, (found, expected)
            for one, other in zip(found, expected):
                assert one[:-1] == other[:-1] and abs(one[-1] - other[-1]) <= 1e-5 * max(1, abs(other[-1])), (one, other)

        def sent(container, part):
            """The last statement that holds `part` as PostgreSQL ran it, with its parameters in place."""
            lines = subprocess.run(["docker", "logs", container], capture_output=True, text=True).stderr.splitlines()
            index = max(i for i, line in enumerate(lines) if " execute " in line and part in line)
            statement = re.split(r"execute [^:]*: ", lines[index], maxsplit=1)[1]
            values = next((line for line in lines[index + 1:index + 3] if "arameters: " in line), "")
            for number, value in reversed(re.findall(r"\$(\d+) = ('(?:[^']|'')*'|NULL)", values)):
                statement = statement.replace("$" + number, value)
            return statement

        def plan(container, psql, part, first=""):
            time.sleep(0.3)
            return psql(first + "EXPLAIN " + sent(container, part))

        # PostGIS.
        places, sql = database(POSTGIS, PLACES)
        metadata = {
            "tables": ["place", "city", "district"], "pages": ["place", "district"], "extensions": [
                {"name": "compass", "schema": "public", "types": [{"type": "geometry", "measures": [
                    {"name": "bearing", "argument": "towards", "methods": [{"name": "azimuth", "function": "bearing"}]}]}]}],
            "relationships": [{"source": "city", "name": "places", "target": "place", "kind": "array", "columns": [{"source": "id", "target": "city_id"}]},
                              {"source": "place", "name": "city", "target": "city", "kind": "object", "columns": [{"source": "city_id", "target": "id"}]}],
            "endpoints": [{"name": "near", "method": "GET", "path": "/api/v1/near", "query": "query ($to: geometry!) { place(order_by: {loc_distance: {to: $to}}, limit: 3) { id } }"}],
            "roles": [
                {"name": "owner", "select": [
                    {"collection": "place", "columns": ["id", "name", "loc", "spot"], "predicate": OWN, "relationships": ["city"], "allow_aggregates": True,
                     "insert_columns": ["id", "name", "loc"], "insert_session_presets": {"owner": "x-hasura-user-id"}, "update_columns": ["name", "loc"]},
                    {"collection": "city", "columns": ["id", "name"], "predicate": {}, "relationships": ["places"]}]},
                {"name": "blind", "select": [{"collection": "place", "columns": ["id", "name"], "predicate": {}}]},
                # Composed: a place that is not one's own shows its name and not where it is.
                {"name": "names", "select": [{"collection": "place", "columns": ["id", "name"], "predicate": {"id": {"_lt": 50}}}]},
                {"name": "spots", "select": [{"collection": "place", "columns": ["id", "loc"], "predicate": OWN}]}],
            "inherited_roles": [{"name": "both", "roles": ["names", "spots"]}]}
        near = serve(places, metadata)

        def rows(statement, psql=sql):
            # Each row as a list, in the statement's order.
            return json.loads(psql(f"SELECT coalesce(json_agg(p), '[]') FROM ({statement}) p"), object_pairs_hook=lambda pairs: [value for _, value in pairs])

        found = data(near, "query near($to: geometry!) { place(order_by: {loc_distance: {to: $to}}, limit: 10) { id loc_distance(to: $to) } }", {"to": HERE})["place"]
        close([[r["id"], r["loc_distance"]] for r in found], rows(f"SELECT id, loc <-> {SQL_HERE} FROM place ORDER BY loc <-> {SQL_HERE} LIMIT 10"))
        shown = plan(places, sql, '"loc" OPERATOR(')
        assert "Index Scan using place_loc_idx" in shown and "Order By" in shown and "Sort" not in shown, shown

        # On the sphere, sorted with the index, and on the spheroid, as `ST_Distance` answers.
        found = data(near, "query ($to: geography!) { place(order_by: {spot_distance: {to: $to}}, limit: 5) { id a: spot_distance(to: $to) b: spot_distance(to: $to, by: spheroid) } }", {"to": HERE})["place"]
        close([[r["id"], r["a"], r["b"]] for r in found],
              rows(f"SELECT id, spot <-> {SQL_HERE}::geography, ST_Distance(spot, {SQL_HERE}::geography) FROM place ORDER BY 2 LIMIT 5"))
        shown = plan(places, sql, '"spot" OPERATOR(')
        assert "Index Scan using place_spot_idx" in shown, shown

        # Farthest first, after a filter, beside another order, and with nothing where the column is null.
        found = data(near, "query ($to: geometry!) { place(where: {id: {_lt: 20}}, order_by: [{loc_distance: {to: $to, direction: desc_nulls_last}}, {id: asc}]) { id loc_distance(to: $to) } }", {"to": HERE})["place"]
        expected = rows(f"SELECT id, loc <-> {SQL_HERE} FROM place WHERE id < 20 ORDER BY 2 DESC NULLS LAST, id")
        assert found[-1] == {"id": 0, "loc_distance": None}
        close([[r["id"], r["loc_distance"]] for r in found[:-1]], expected[:-1])
        # Through relationships: each city's nearest, and places by their city's distance.
        found = data(near, """query ($to: geometry!) { city(order_by: {centre_distance: {to: $to}}) { id places(order_by: {loc_distance: {to: $to}}, limit: 2) { id } }
            place(where: {id: {_gt: 0, _lt: 9}}, order_by: [{city: {centre_distance: {to: $to}}}, {id: asc}]) { id } }""", {"to": HERE})
        for city in found["city"]:
            assert [p["id"] for p in city["places"]] == [i for [i] in rows(f"SELECT id FROM place WHERE city_id = {city['id']} ORDER BY loc <-> {SQL_HERE} LIMIT 2")]
        assert [p["id"] for p in found["place"]] == [i for [i] in rows(
            f"SELECT p.id FROM place p JOIN city c ON c.id = p.city_id WHERE p.id BETWEEN 1 AND 8 ORDER BY c.centre <-> {SQL_HERE}, p.id")]
        # In a total's nodes, over REST, and what one declared for itself.
        total = data(near, "query ($to: geometry!) { place_aggregate(order_by: {loc_distance: {to: $to}}, limit: 3) { aggregate { count } nodes { id loc_distance(to: $to) loc_bearing(towards: $to) } } }", {"to": HERE})["place_aggregate"]
        close([[n["id"], n["loc_distance"], n["loc_bearing"]] for n in total["nodes"]],
              rows(f"SELECT id, loc <-> {SQL_HERE}, ST_Azimuth(loc, {SQL_HERE}) FROM place ORDER BY 2 LIMIT 3"))
        with urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{near}/api/v1/near?" + urllib.parse.urlencode({"to": json.dumps(HERE)}),
                                                           headers={"x-hasura-admin-secret": admin}), timeout=10) as response:
            assert [row["id"] for row in json.load(response)] == [n["id"] for n in total["nodes"]]
        # A table's own column of the name keeps it.
        assert data(near, "{ place_by_pk(id: 1) { hidden_distance } }") == {"place_by_pk": {"hidden_distance": "my own"}}

        # What a role reads bounds what it can measure.
        measured = "query ($to: geometry!) { place(order_by: {loc_distance: {to: $to}}, limit: 10) { id loc_distance(to: $to) } }"
        found = data(near, measured, {"to": HERE}, role="owner")["place"]
        close([[r["id"], r["loc_distance"]] for r in found], rows(f"SELECT id, loc <-> {SQL_HERE} FROM place WHERE owner = 'u1' ORDER BY 2 LIMIT 10"))
        names("field 'loc_distance' not found in type: 'place'", near, '{ place(limit: 1) { loc_distance(to: {type: "Point", coordinates: [1, 2]}) } }', role="blind")
        names("field 'loc_distance' not found in type: 'place_order_by'", near, '{ place(order_by: {loc_distance: {to: {type: "Point", coordinates: [1, 2]}}}, limit: 1) { id } }', role="blind")
        names("field 'centre_distance' not found in type: 'city_order_by'", near, "query ($to: geometry!) { place(order_by: {city: {centre_distance: {to: $to}}}, limit: 1) { id } }", {"to": HERE}, role="owner")
        listed = json.dumps(data(near, "{ __schema { types { name fields { name } inputFields { name } } } }", role="blind"))
        assert "_distance" not in listed.replace("hidden_distance", ""), listed
        # A composed role is shown no distance of a cell it is not shown, and no order by one.
        found = data(near, "query ($to: geometry!) { place(where: {id: {_lt: 50}}, order_by: [{loc_distance: {to: $to}}, {id: asc}]) { id name loc loc_distance(to: $to) } }", {"to": HERE}, role="both")["place"]
        hidden = [r for r in found if r["loc"] is None]
        assert len(found) == 50 and len(hidden) > 30 and all(r["loc_distance"] is None for r in hidden)
        found_by_both = found
        assert [r["id"] for r in hidden] == sorted(r["id"] for r in hidden) and found[-len(hidden):] == hidden
        # What a write returns, and a write's own filter.
        found = data(near, """mutation ($at: geometry!, $to: geometry!) { insert_place(objects: [{id: 90001, name: "new", loc: $at}]) { returning { id loc_distance(to: $to) } } }""",
                     {"at": {"type": "Point", "coordinates": [0, 0]}, "to": {"type": "Point", "coordinates": [3, 4]}}, role="owner")
        assert found == {"insert_place": {"returning": [{"id": 90001, "loc_distance": 5}]}}, found
        found = data(near, 'mutation ($to: geometry!) { update_place(where: {id: {_eq: 90001}}, _set: {name: "moved"}) { returning { name loc_distance(to: $to) } } }',
                     {"to": {"type": "Point", "coordinates": [3, 4]}}, role="owner")
        assert found == {"update_place": {"returning": [{"name": "moved", "loc_distance": 5}]}}, found
        # A subscriber is sent the nearest as they change.
        live = client(int(near), {"x-hasura-admin-secret": admin})
        live.subscribe("1", "subscription ($to: geometry!) { place(order_by: {loc_distance: {to: $to}}, limit: 1) { id } }", variables={"to": {"type": "Point", "coordinates": [120, 60]}})
        first = live.next("1")["data"]["place"]
        assert first == [{"id": i} for [i] in rows("SELECT id FROM place ORDER BY loc <-> ST_SetSRID(ST_MakePoint(120, 60), 4326) LIMIT 1")], first
        sql("INSERT INTO place (id, owner, name, loc) VALUES (90002, 'u1', 'far', ST_SetSRID(ST_MakePoint(120, 60), 4326))")
        assert live.next("1")["data"]["place"] == [{"id": 90002}]
        live.socket.close()
        # Values are bound, and mistakes are the caller's.
        for value in ["x'); DROP TABLE place; --", 7, {"type": "Point"}, None]:
            assert "INTERNAL" not in error(near, "query ($to: geometry!) { place(limit: 1) { loc_distance(to: $to) } }", {"to": value}).upper(), value
        for wrong in ("{ place { loc_distance } }", '{ place { spot_distance(to: "x", by: other) } }', "{ place(order_by: {loc_distance: asc}) { id } }", "{ place(order_by: {loc_distance: {}}) { id } }"):
            error(near, wrong)

        # Pages of what is near: every row once, though ten are equally far and some are nowhere.
        def pages(kind, order, where="{id: {_gt: 19990}}", size=7, backward=False, **who):
            seen, cursor = [], None
            while True:
                at = f'{"last" if backward else "first"}: {size}' + (f', {"before" if backward else "after"}: "{cursor}"' if cursor else "")
                found = data(near, "query ($to: %s!) { place_page(%s, where: %s, order_by: %s) { items { id } nextCursor previousCursor } }" % (kind, at, where, order), {"to": HERE}, **who)["place_page"]
                ids = [r["id"] for r in found["items"]]
                seen = ids + seen if backward else seen + ids
                cursor = found["previousCursor" if backward else "nextCursor"]
                if not cursor:
                    return seen

        few = "(id > 19990 OR id = 0)"
        for kind, order, exact in (
                ("geometry", "{loc_distance: {to: $to}}", f"loc <-> {SQL_HERE}, id"),
                ("geography", "{spot_distance: {to: $to}}", f"spot <-> {SQL_HERE}::geography, id"),
                ("geography", "{spot_distance: {to: $to, by: spheroid, direction: desc}}", f"ST_Distance(spot, {SQL_HERE}::geography) DESC, id"),
                ("geography", "[{owner: asc}, {spot_distance: {to: $to, direction: asc_nulls_first}}, {id: desc}]", f"owner, spot <-> {SQL_HERE}::geography NULLS FIRST, id DESC")):
            expected = [i for [i] in rows(f"SELECT id FROM place WHERE {few} ORDER BY {exact}")]
            for backward in (False, True):
                assert pages(kind, order, "{_or: [{id: {_gt: 19990}}, {id: {_eq: 0}}]}", backward=backward) == expected, (order, backward)
        assert pages("geometry", "{loc_distance: {to: $to}}", size=3, role="owner") == [i for [i] in rows(
            f"SELECT id FROM place WHERE id > 19990 AND owner = 'u1' ORDER BY loc <-> {SQL_HERE}, id")]
        # A composed role's hidden places come last, and their position is not told.
        # The same page over REST.
        query = urllib.parse.urlencode({"first": 4, "fields": "id", "order_by": json.dumps([{"loc_distance": {"to": HERE}}])})
        with urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{near}/api/v1/pages/place?{query}", headers={"x-hasura-admin-secret": admin}), timeout=10) as response:
            assert [row["id"] for row in json.load(response)["items"]] == [i for [i] in rows(f"SELECT id FROM place ORDER BY loc <-> {SQL_HERE}, id LIMIT 4")]
        both = pages("geometry", "{loc_distance: {to: $to}}", "{id: {_lt: 50}}", role="both")
        assert both == [r["id"] for r in found_by_both], (both, found_by_both)
        first = data(near, "query ($to: geometry!) { place_page(first: 2, order_by: {loc_distance: {to: $to}}) { nextCursor } }", {"to": HERE})["place_page"]["nextCursor"]
        names("invalid-cursor", near, 'query ($to: geometry!) { place_page(first: 2, after: "%s", order_by: {loc_distance: {to: $to}}) { items { id } } }' % first, {"to": {"type": "Point", "coordinates": [1, 1]}})
        shown = plan(places, sql, '"_pggql_key_1"')
        assert "Index Scan using place_loc_idx" in shown, shown

        # How far, with the index; between two distances; and on the spheroid.
        for kind, column, by, measured_sql, narrow in (
                ("geometry", "loc", "", f"loc <-> {SQL_HERE}", (1, 3)),
                ("geography", "spot", "", f"spot <-> {SQL_HERE}::geography", (100000, 300000)),
                ("geography", "spot", ", by: spheroid", f"ST_Distance(spot, {SQL_HERE}::geography)", (100000, 300000))):
            low, high = narrow
            for bounds, exact in ((f"_lte: {high}", f"<= {high}"), (f"_lt: {high}", f"< {high}"), (f"_gt: {low}, _lte: {high}", f"BETWEEN {low} AND {high}"), (f"_gte: {high * 5}", f">= {high * 5}")):
                found = data(near, "query ($to: %s!) { place(where: {id: {_gt: 15000}, %s_distance: {to: $to%s, %s}}, order_by: {id: asc}) { id } }" % (kind, column, by, bounds), {"to": HERE})["place"]
                expected = [i for [i] in rows(f"SELECT id FROM place WHERE id > 15000 AND {measured_sql} {exact} ORDER BY id LIMIT 6000")]
                assert expected and [r["id"] for r in found] == expected, (column, by, bounds, len(found), len(expected))
            data(near, "query ($to: %s!) { place(where: {%s_distance: {to: $to%s, _lte: %d}}) { id } }" % (kind, column, by, low), {"to": HERE})
            shown = plan(places, sql, "dwithin")
            assert f"place_{column}_idx" in shown, shown
        # Nearest, but no farther than: also of related rows, not, and in a write.
        found = data(near, "query ($to: geography!) { place(where: {spot_distance: {to: $to, _lte: 200000}}, order_by: {spot_distance: {to: $to}}, limit: 5) { id } }", {"to": HERE})["place"]
        assert [r["id"] for r in found] and len(found) == 5
        found = data(near, "query ($to: geometry!) { city(where: {places: {loc_distance: {to: $to, _lt: 0.005}}}, order_by: {id: asc}) { id } }", {"to": {"type": "Point", "coordinates": [3.26, 7.5]}})["city"]
        assert [r["id"] for r in found] == [i for [i] in rows("SELECT DISTINCT city_id FROM place WHERE city_id IS NOT NULL AND ST_DWithin(loc, ST_SetSRID(ST_MakePoint(3.26, 7.5), 4326), 0.004) ORDER BY 1")]
        found = data(near, 'mutation ($to: geometry!) { update_place(where: {loc_distance: {to: $to, _lte: 0.0001}, id: {_gt: 30000, _lt: 30011}}, _set: {name: "spire"}) { affected_rows } }',
                     {"to": {"type": "Point", "coordinates": [3.26, 7.5]}}, role="owner")
        assert found == {"update_place": {"affected_rows": 10}}, found
        # A bound that is not there is not a filter that keeps every row.
        for wrong in ("{to: $to}", "{_lte: 5}", '{to: $to, _lte: "far"}', "{to: $to, _lte: null}"):
            assert "INTERNAL" not in error(near, "query ($to: geometry!) { place(where: {loc_distance: %s}) { id } }" % wrong, {"to": HERE}).upper(), wrong
        # Nothing is nearer than nought, and no number is a fault of the server's.
        for kind, column in (("geometry", "loc"), ("geography", "spot")):
            for bound, some in (("_lte: -1", False), ("_lt: 0", False), ("_lte: 1e300", True), ("_lt: 1e300", True), ("_lte: 0", False), ("_gte: -1e300", True)):
                found = data(near, "query ($to: %s!) { place(where: {id: {_lt: 20}, %s_distance: {to: $to, %s}}) { id } }" % (kind, column, bound), {"to": HERE})["place"]
                assert bool(found) == some, (column, bound, found)
        for extreme in ("simplify: 1e300", "simplify: 0", "digits: 0", "centre: true, simplify: 1e300"):
            assert len(data(near, "{ district { outline(%s) } }" % extreme)["district"]) == 6, extreme
        # By halving a distance one could find a place, so it takes the column's grant.
        for role, wrong in (("blind", "{loc_distance: {to: $to, _lte: 5}}"), ("blind", "{_not: {loc_distance: {to: $to, _lte: 5}}}"), ("owner", "{city: {centre_distance: {to: $to, _lte: 5}}}")):
            names("_distance' not found in type: '", near, "query ($to: geometry!) { place(where: %s) { id } }" % wrong, {"to": HERE}, role=role)
        names("field 'loc_distance' not found in type: 'place_order_by'", near, "query ($to: geometry!) { place_page(first: 1, order_by: {loc_distance: {to: $to}}) { items { id } nextCursor } }", {"to": HERE}, role="blind")
        found = data(near, "query ($to: geometry!) { place(where: {id: {_lt: 50}, loc_distance: {to: $to, _gte: 0}}) { id loc } }", {"to": HERE}, role="both")["place"]
        assert found and all(r["loc"] for r in found), "a filter told of a cell that is not shown"

        # Less of a shape than all of it.
        def shape(expression, digits=15):
            return f"ST_AsGeoJSON({expression}, {digits}, 4)::json"
        found = data(near, """{ district(order_by: {id: asc}) { id middle: outline(centre: true, digits: 3) rough: outline(simplify: 0.1, digits: 2) flat: land(simplify: 0.1) outline
            outline_area outline_length land_area road_length } }""")["district"]
        expected = rows(f"""SELECT id, {shape('ST_Centroid(outline)', 3)} a, {shape('ST_SimplifyPreserveTopology(outline, 0.1)', 2)} b, {shape('ST_SimplifyPreserveTopology(land::geometry, 0.1)')} c,
            {shape('outline')} d, ST_Area(outline) e, ST_Length(outline) f, ST_Area(land) g, ST_Length(road) h FROM district ORDER BY id""")
        # The helper reads objects as lists, so both sides are.
        flat = lambda value: json.loads(json.dumps(value), object_pairs_hook=lambda pairs: [v for _, v in pairs])  # noqa: E731
        assert [flat(r) for r in found] == expected, (flat(found)[0], expected[0])
        assert len(json.dumps(found[4]["rough"])) * 4 < len(json.dumps(found[4]["outline"]))
        found = data(near, "{ district(where: {land_area: {_gt: 20000000000}}, order_by: {land_area: {direction: desc_nulls_last}}) { id } }")["district"]
        assert [r["id"] for r in found] == [i for [i] in rows("SELECT id FROM district WHERE ST_Area(land) > 20000000000 ORDER BY ST_Area(land) DESC")] != []
        found = data(near, "{ district_page(first: 2, order_by: {outline_area: {direction: desc_nulls_last}}) { items { id } nextCursor } }")["district_page"]
        assert [r["id"] for r in found["items"]] == [5, 4]
        found = data(near, '{ district_page(first: 9, after: "%s", order_by: {outline_area: {direction: desc_nulls_last}}) { items { id } nextCursor } }' % found["nextCursor"])["district_page"]
        assert found == {"items": [{"id": i} for i in (3, 2, 1, 6)], "nextCursor": None}
        for wrong in ("digits: 16", "digits: -1", "simplify: -1", 'simplify: "much"'):
            assert "INTERNAL" not in error(near, "{ district { outline(%s) } }" % wrong).upper(), wrong
        # What a write returns can be made smaller too.
        found = data(near, "mutation ($at: geometry!) { insert_place_one(object: {id: 90003, name: \"thin\", loc: $at}) { loc(digits: 1) } }", {"at": {"type": "Point", "coordinates": [1.234, 5.678]}}, role="owner")
        assert found["insert_place_one"]["loc"]["coordinates"] == [1.2, 5.7], found

        # The box around what was found, of those rows alone.
        box = "json_build_array(ST_XMin(e), ST_YMin(e), ST_XMax(e), ST_YMax(e))"
        found = data(near, "{ place_aggregate(where: {id: {_lt: 100}}) { aggregate { count extent { loc spot } } } district_aggregate { aggregate { extent { outline } } } }")
        [[expected]] = rows(f"SELECT {box} FROM (SELECT ST_Extent(loc) e FROM place WHERE id < 100) q")
        [[districts]] = rows(f"SELECT {box} FROM (SELECT ST_Extent(outline) e FROM district) q")
        assert found == {"place_aggregate": {"aggregate": {"count": 100, "extent": {"loc": expected, "spot": expected}}}, "district_aggregate": {"aggregate": {"extent": {"outline": districts}}}}, (found, expected)
        assert data(near, "{ place_aggregate(where: {id: {_eq: 0}}) { aggregate { extent { loc } } } }") == {"place_aggregate": {"aggregate": {"extent": {"loc": None}}}}
        found = data(near, "{ place_aggregate(where: {id: {_lt: 100}}) { aggregate { extent { loc } } } }", role="owner")["place_aggregate"]["aggregate"]["extent"]["loc"]
        assert found == rows(f"SELECT {box} FROM (SELECT ST_Extent(loc) e FROM place WHERE id < 100 AND owner = 'u1') q")[0][0]
        error(near, "{ place_aggregate { aggregate { extent { id } } } }")

        # A missing index is told of, once, where the table is served and large.
        def warned(log):
            return re.findall(r"public\.(\S+) has no index for location", log.read_text())
        assert warned(directory / f"log-{near}") == ["place.hidden"]
        _, _, log = start(places, {"tables": ["unindexed", "place"]})
        assert warned(log) == ["place.hidden", "unindexed.loc"], log.read_text()
        # It is there with no metadata at all, can be narrowed, and be left out.
        fields = '{ __type(name: "place") { fields { name } } }'
        for entry, expected in (({"name": "postgis", "only": ["place.loc"]}, {"loc_distance", "loc_area", "loc_length"}), ({"name": "postgis", "only": []}, set())):
            port_ = serve(places, dict(metadata, roles=[], inherited_roles=[], endpoints=[], extensions=[entry]))
            listed = {f["name"] for f in data(port_, fields)["__type"]["fields"]}
            assert {name for name in listed if name.endswith(("_distance", "_area", "_length"))} - {"hidden_distance"} == expected, (entry, listed)

        def with_types(**call):
            return dict(metadata, extensions=[{"name": "own", "schema": "public", "types": [
                {"type": "geometry", "measures": [{"name": "guess", "methods": [dict({"name": "m"}, **call)]}]}]}])

        refused(places, with_types(function="shaky"), "UnsupportedExtensionFunction", "shaky")
        refused(places, with_types(function="pg_sleep"), "UnknownExtensionFunction", "pg_sleep")
        refused(places, with_types(operator="<-> 0 OR"), "InvalidExtension", "<->")
        refused(places, dict(metadata, extensions=[{"name": "vector"}]), "ExtensionNotInstalled", "vector")
        refused(places, dict(metadata, extensions=[{"name": "postgis", "only": ["place.name"]}]), "UnknownExtensionColumn", "place.name")

        # pgvector, text search and pg_trgm.
        documents, sql_documents = database(PGVECTOR, DOCUMENTS)
        library = serve(documents, {
            "tables": ["document"], "pages": ["document"], "extensions": [{"name": "vector"}, {"name": "text_search"}, {"name": "pg_trgm", "only": ["document.title"]}],
            "roles": [{"name": "owner", "select": [{"collection": "document", "columns": ["id", "title", "body", "embedding"], "predicate": OWN,
                                                   "insert_columns": ["id", "title", "embedding"], "insert_session_presets": {"owner": "x-hasura-user-id"}}]},
                      {"name": "blind", "select": [{"collection": "document", "columns": ["id", "note"], "predicate": {}}]}]})

        def written(statement):
            return rows(statement, sql_documents)

        # A search may send the list a model gives, or the type's own text.
        target = [0.1, 0.9, 0.3]
        text = "'[0.1,0.9,0.3]'::extensions.vector"
        op = "OPERATOR(extensions.%s)"
        for by, operator in ((None, "<=>"), ("l2", "<->"), ("negative_inner_product", "<#>")):
            chosen = f", by: {by}" if by else ""
            for value in (target, "[0.1,0.9,0.3]"):
                found = data(library, "query ($to: vector!) { document(where: {id: {_gt: 0}}, order_by: {embedding_distance: {to: $to%s}}, limit: 5) { id embedding_distance(to: $to%s) } }" % (chosen, chosen), {"to": value})["document"]
                exact = written(f"SELECT id, embedding {op % operator} {text} FROM document WHERE embedding IS NOT NULL ORDER BY 2 LIMIT 5")
                close([[r["id"], r["embedding_distance"]] for r in found], exact)
        data(library, "query ($to: vector!) { document(order_by: {embedding_distance: {to: $to}}, limit: 5) { id } }", {"to": target})
        shown = plan(documents, sql_documents, '"embedding" OPERATOR(')
        assert "Index Scan using document_embedding_idx" in shown and "Sort" not in shown, shown
        found = data(library, "query ($to: vector!) { document(order_by: {embedding_distance: {to: $to}}, limit: 5) { id } }", {"to": target}, role="owner")["document"]
        own = {i for [i] in written("SELECT id FROM document WHERE owner = 'u1'")}
        assert len(found) == 5 and all(r["id"] in own for r in found)
        assert data(library, "mutation ($e: vector!) { insert_document_one(object: {id: 9001, title: \"list\", embedding: $e}) { embedding embedding_distance(to: $e, by: l2) } }", {"e": [1, 2, 3]}, role="owner") == {
            "insert_document_one": {"embedding": "[1,2,3]", "embedding_distance": 0}}
        assert "INTERNAL" not in error(library, "query ($to: vector!) { document(limit: 1) { embedding_distance(to: $to) } }", {"to": [1, 2]}).upper()

        # Text search: a filter with the index, and a rank.
        search = 'query ($q: String!) { document(where: {body_matches: $q}, order_by: [{body_rank: {query: $q}}, {id: asc}], limit: 5) { id body_rank(query: $q) c: body_rank(query: $q, by: cover_density) } }'
        for words in ("cat", "cat -dog", '"dog bark" or water', "'; DROP TABLE document; --", "nothing"):
            quoted = words.replace("'", "''")
            found = data(library, search, {"q": words})["document"]
            exact = written(f"SELECT id, ts_rank(body, q), ts_rank_cd(body, q) FROM document, websearch_to_tsquery('{quoted}') q WHERE body @@ q ORDER BY 2 DESC NULLS LAST, id LIMIT 5")
            assert [r["id"] for r in found] == [r[0] for r in exact], (words, found, exact)
            if exact:
                close([[r["id"], r["c"], r["body_rank"]] for r in found], [[a, c, b] for a, b, c in exact])
        data(library, 'query ($q: String!) { document(where: {body_matches: $q, id: {_lt: 100000}}) { id } }', {"q": "bark water"})
        shown = plan(documents, sql_documents, '"body" OPERATOR(')
        assert "document_body_idx" in shown, shown
        # A search left out is not a search for everything.
        for left_out in ({}, {"q": None}):
            names("unexpected null value for type 'String'", library, "query ($q: String) { document(where: {body_matches: $q}) { id } }", left_out)
        # Similar titles, and only on the column that was asked for.
        found = data(library, '{ document(where: {title_similar: "harbor report 17"}, order_by: [{title_similarity: {to: "harbor report 17"}}, {id: asc}], limit: 5) { id title_similarity(to: "harbor report 17") } }')["document"]
        close([[r["id"], r["title_similarity"]] for r in found],
              written(f"SELECT id, extensions.similarity(title, 'harbor report 17') FROM document WHERE title {op % '%'} 'harbor report 17' ORDER BY 2 DESC, id LIMIT 5"))
        # So few rows are quicker read whole, and here it matters that they need not be.
        shown = plan(documents, sql_documents, '"title" OPERATOR(', "SET enable_seqscan = off;")
        assert "document_title_idx" in shown, shown
        names("field 'note_similar' not found in type: 'document_bool_exp'", library, '{ document(where: {note_similar: "n"}) { id } }')
        for attempt in ('{ document(where: {body_matches: "cat"}) { id } }', '{ document(where: {title_similar: "river"}) { id } }', '{ document(where: {_not: {body_matches: "cat"}}) { id } }',
                        '{ document(order_by: {title_similarity: {to: "river"}}) { id } }', '{ document { body_rank(query: "cat") } }'):
            error(library, attempt, role="blind")
        assert data(library, 'mutation { delete_document(where: {title_similar: "list", id: {_eq: 9001}}) { affected_rows } }') == {"delete_document": {"affected_rows": 1}}

        # A rank and a similarity can be compared and paged by, exactly though they are `real`; a vector's distance, whose index skips rows, is not paged by.
        found = data(library, '{ document(where: {title_similarity: {to: "river report 4", _gte: 0.5}, id: {_lt: 1000}}, order_by: {id: asc}) { id } }')["document"]
        assert [r["id"] for r in found] == [i for [i] in written("SELECT id FROM document WHERE extensions.similarity(title, 'river report 4') >= 0.5::real AND id < 1000 ORDER BY id")] != []
        seen, after = [], ""
        while after is not None:
            found = data(library, '{ document_page(first: 9%s, where: {id: {_lt: 60}}, order_by: {title_similarity: {to: "river report 4"}}) { items { id } nextCursor } }' % after)["document_page"]
            seen += [r["id"] for r in found["items"]]
            after = found["nextCursor"] and ', after: "%s"' % found["nextCursor"]
        assert seen == [i for [i] in written("SELECT id FROM document WHERE id < 60 ORDER BY extensions.similarity(title, 'river report 4') DESC NULLS LAST, id")], seen
        names("invalid-page", library, "{ document_page(first: 2, order_by: {embedding_distance: {to: [1, 2, 3]}}) { items { id } } }")

        # Nothing is added that was not asked for.
        plain = serve(documents, {"tables": ["document"]})
        assert not [f for t in data(plain, "{ __schema { types { fields { name } } } }")["__schema"]["types"] for f in t["fields"] or [] if f["name"].startswith(("embedding_", "body_", "title_"))]
    print("extensions passed: distance, rank and similarity equal hand-written SQL, on their indexes, and show nobody what they may not read")


if __name__ == "__main__":
    main()
