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
            "tables": ["place", "city"], "pages": ["place"], "extensions": [
                {"name": "postgis"},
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
        names("UnknownOutputField", near, '{ place(limit: 1) { loc_distance(to: {type: "Point", coordinates: [1, 2]}) } }', role="blind")
        names("InvalidFieldArgument", near, '{ place(order_by: {loc_distance: {to: {type: "Point", coordinates: [1, 2]}}}, limit: 1) { id } }', role="blind")
        names("InvalidFieldArgument", near, "query ($to: geometry!) { place(order_by: {city: {centre_distance: {to: $to}}}, limit: 1) { id } }", {"to": HERE}, role="owner")
        listed = json.dumps(data(near, "{ __schema { types { name fields { name } inputFields { name } } } }", role="blind"))
        assert "_distance" not in listed.replace("hidden_distance", ""), listed
        # A composed role is shown no distance of a cell it is not shown, and no order by one.
        found = data(near, "query ($to: geometry!) { place(where: {id: {_lt: 50}}, order_by: [{loc_distance: {to: $to}}, {id: asc}]) { id name loc loc_distance(to: $to) } }", {"to": HERE}, role="both")["place"]
        hidden = [r for r in found if r["loc"] is None]
        assert len(found) == 50 and len(hidden) > 30 and all(r["loc_distance"] is None for r in hidden)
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
        # A page needs a position that can be compared.
        error(near, "query ($to: geometry!) { place_page(first: 2, order_by: {loc_distance: {to: $to}}) { items { id } } }", {"to": HERE})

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
            "tables": ["document"], "extensions": [{"name": "vector"}, {"name": "text_search"}, {"name": "pg_trgm", "only": ["document.title"]}],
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
        assert "UnsetFilterVariable" in error(library, "query ($q: String) { document(where: {body_matches: $q}) { id } }")
        assert data(library, "query ($q: String) { document(where: {body_matches: $q}) { id } }", {"q": None}) == {"document": []}
        # Similar titles, and only on the column that was asked for.
        found = data(library, '{ document(where: {title_similar: "harbor report 17"}, order_by: [{title_similarity: {to: "harbor report 17"}}, {id: asc}], limit: 5) { id title_similarity(to: "harbor report 17") } }')["document"]
        close([[r["id"], r["title_similarity"]] for r in found],
              written(f"SELECT id, extensions.similarity(title, 'harbor report 17') FROM document WHERE title {op % '%'} 'harbor report 17' ORDER BY 2 DESC, id LIMIT 5"))
        # So few rows are quicker read whole, and here it matters that they need not be.
        shown = plan(documents, sql_documents, '"title" OPERATOR(', "SET enable_seqscan = off;")
        assert "document_title_idx" in shown, shown
        names("InvalidFieldArgument", library, '{ document(where: {note_similar: "n"}) { id } }')
        for attempt in ('{ document(where: {body_matches: "cat"}) { id } }', '{ document(where: {title_similar: "river"}) { id } }', '{ document(where: {_not: {body_matches: "cat"}}) { id } }',
                        '{ document(order_by: {title_similarity: {to: "river"}}) { id } }', '{ document { body_rank(query: "cat") } }'):
            error(library, attempt, role="blind")
        assert data(library, 'mutation { delete_document(where: {title_similar: "list", id: {_eq: 9001}}) { affected_rows } }') == {"delete_document": {"affected_rows": 1}}

        # Nothing is added that was not asked for.
        plain = serve(documents, {"tables": ["document"]})
        assert not [f for t in data(plain, "{ __schema { types { fields { name } } } }")["__schema"]["types"] for f in t["fields"] or [] if f["name"].startswith(("embedding_", "body_", "title_"))]
    print("extensions passed: distance, rank and similarity equal hand-written SQL, on their indexes, and show nobody what they may not read")


if __name__ == "__main__":
    main()
