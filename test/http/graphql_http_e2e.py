"""GraphQL over HTTP at /v1/graphql (G3.01): methods, batching, persisted
documents, headers, errors and compression.

    zig build && python3 test/http/graphql_http_e2e.py
"""
import contextlib
import gzip
import hashlib
import http.client
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import urllib.parse
import uuid

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
from replay import POSTGRES, docker, free_port, http_ok, port, wait  # noqa: E402
sys.path.insert(0, str(ROOT / "test"))
from bind import bind  # noqa: E402

READ = "query($id: Int!) { todo_by_pk(id: $id) { id title } }"
ADD = "mutation($id: Int!) { insert_todo_one(object: {id: $id, title: \"added\"}) { id } }"
ALL = "{ todo(order_by: {id: asc}) { id title } }"
DONE = "{ todo { done } }"
JSON = "application/json"
GRAPHQL = "application/graphql-response+json"


def sha(text):
    return hashlib.sha256(text.encode()).hexdigest()


def persisted(text, **extra):
    return dict(extra, extensions={"persistedQuery": {"version": 1, "sha256Hash": sha(text)}})


METADATA = {
    "version": 1, "tables": ["todo", "gone"], "persisted": [READ, ADD, DONE],
    "roles": [{"name": "user", "select": [{
        "collection": "todo", "columns": ["id", "title"], "insert_columns": ["id", "title"],
        "predicate": {"user_id": {"_eq": {"session": "x-hasura-user-id"}}},
        "insert_session_presets": {"user_id": "x-hasura-user-id"}}]}],
}


def main():
    key = secrets.token_hex(32)
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        directory = Path(directory)
        db = docker("run", "-d", "-p", "127.0.0.1::5432", "--name", "pg-gql-http-" + uuid.uuid4().hex,
                    "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + key, POSTGRES)
        scope.callback(docker, "rm", "-f", "-v", db)
        wait(lambda: subprocess.run(
            ["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]
        ).returncode == 0, "database startup")

        def psql(statement):
            return subprocess.run(
                ["docker", "exec", "-i", db, "psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-U", "pggql"],
                input=statement, text=True, check=True, timeout=60, capture_output=True).stdout.strip()

        psql("CREATE TABLE todo (id integer PRIMARY KEY, user_id integer NOT NULL, title text, done boolean);"
             "CREATE TABLE gone (id integer PRIMARY KEY);"
             "INSERT INTO todo SELECT n, 1, repeat('seeded ', 4), false FROM generate_series(1, 40) n;")
        bind("pggql", "127.0.0.1", port(db, 5432), "pggql", key)
        served = directory / "metadata.json"
        served.write_text(json.dumps(METADATA))
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
        def serve(**settings):
            listen = free_port()
            with (directory / f"server-{listen}.log").open("w") as sink:
                process = subprocess.Popen(
                    [str(ROOT / "zig-out/bin/pg-gql-server")], stdout=subprocess.DEVNULL, stderr=sink,
                    env=dict(clean, PG_GQL_DB_PORT=port(db, 5432), PG_GQL_DB_PASSWORD=key, PG_GQL_ADMIN_SECRET=key,
                             PG_GQL_LISTEN_HOST="127.0.0.1", PG_GQL_LISTEN_PORT=listen,
                             PG_GQL_METADATA_FILE=str(served), **settings))
            scope.callback(process.wait, timeout=10)
            scope.callback(process.terminate)
            wait(lambda: process.poll() is None and http_ok(f"http://127.0.0.1:{listen}/readyz"), "startup")
            return listen

        listen = serve()

        user = {"x-hasura-admin-secret": key, "x-hasura-role": "user", "x-hasura-user-id": "1"}

        def send(body=None, method="POST", path="/v1/graphql", headers={}):
            sent = {"Content-Type": JSON, **user, **headers}
            connection = http.client.HTTPConnection("127.0.0.1", int(listen), timeout=10)
            with contextlib.closing(connection):
                raw = body if isinstance(body, (bytes, type(None))) else json.dumps(body).encode()
                connection.request(method, path, raw, {k: v for k, v in sent.items() if v is not None})
                response = connection.getresponse()
                content = response.read()
                if response.headers["Content-Encoding"] == "gzip":
                    content = gzip.decompress(content)
                return response.status, response.headers, json.loads(content) if content else None

        def data(body, **kwargs):
            status, _, answer = send(body, **kwargs)
            assert status == 200 and not answer.get("errors"), (body, status, answer)
            return answer["data"]

        def message(answer):
            return answer["errors"][0]["message"]

        def count():
            return int(psql("SELECT count(*) FROM todo"))

        first = {"query": READ, "variables": {"id": 1}}
        row = data(first)["todo_by_pk"]
        assert row["id"] == 1, row

        # One path. The old one is gone, whatever the method.
        for method, body in (("POST", first), ("GET", None), ("OPTIONS", None)):
            status, _, _ = send(body, method=method, path="/graphql")
            assert status == (204 if method == "OPTIONS" else 404), (method, status)
        for method in ("HEAD", "PUT", "DELETE", "PATCH"):
            status, headers, _ = send(method=method)
            assert status == 405 and headers["Allow"] == "GET, POST, OPTIONS", (method, status)

        # GET reads; it never writes, by text or by hash.
        def get(**parameters):
            encoded = {k: v if isinstance(v, str) else json.dumps(v) for k, v in parameters.items()}
            return send(method="GET", path="/v1/graphql?" + urllib.parse.urlencode(encoded))

        assert get(query=READ, variables={"id": 1})[2]["data"]["todo_by_pk"] == row
        assert get(**persisted(READ, variables={"id": 1}))[2]["data"]["todo_by_pk"] == row
        for attempt in (get(query=ADD, variables={"id": 100}), get(**persisted(ADD, variables={"id": 100}))):
            assert attempt[0] == 405 and count() == 40, attempt

        # Persisted documents: declared by the project, never by a client.
        assert data(persisted(READ, variables={"id": 1}))["todo_by_pk"] == row
        assert data(persisted(READ, query=READ, variables={"id": 1}))["todo_by_pk"] == row
        for accept, expected in ((JSON, 200), (GRAPHQL, 400)):
            status, _, answer = send(persisted(ALL), headers={"Accept": accept})
            assert status == expected and message(answer) == "PersistedQueryNotFound", (status, answer)
            assert answer["errors"][0]["extensions"]["code"] == "PERSISTED_QUERY_NOT_FOUND", answer
        assert data(persisted(ALL, query=ALL))["todo"], "a client may still send the text"
        assert message(send(persisted(ALL))[2]) == "PersistedQueryNotFound", "nothing was registered"
        status, _, answer = send(persisted(READ, query=ALL))
        assert status == 400 and "does not match" in message(answer), answer
        for broken in ({"version": 2, "sha256Hash": sha(READ)}, {"version": 1, "sha256Hash": "ab"}, "text"):
            status, _, answer = send({"extensions": {"persistedQuery": broken}})
            assert status == 400 and "version 1" in message(answer), (broken, answer)
        # A declared document is authorized like any other.
        status, _, answer = send(persisted(DONE))
        assert answer.get("errors") and not answer.get("data"), answer

        # A batch answers in order; one failure stays in its place and each
        # entry is its own transaction.
        batch = [first, {"query": ADD, "variables": {"id": 101}}, {"query": "{"},
                 {"query": ADD, "variables": {"id": 101}}, persisted(ADD, variables={"id": 102}), {"query": ALL}]
        status, headers, answers = send(batch)
        assert status == 200 and headers.get_content_type() == JSON and len(answers) == len(batch), answers
        assert answers[0]["data"]["todo_by_pk"] == row and answers[1]["data"]["insert_todo_one"] == {"id": 101}
        assert "not a valid graphql query" in message(answers[2]) and "data" not in answers[2], answers[2]
        assert answers[3]["errors"][0]["extensions"]["code"] == "constraint-violation", answers[3]
        assert answers[4]["data"]["insert_todo_one"] == {"id": 102}, answers[4]
        assert [r["id"] for r in answers[5]["data"]["todo"]][-2:] == [101, 102] and count() == 42
        # A malformed or oversized batch runs nothing.
        add = {"query": ADD, "variables": {"id": 103}}
        for bad in ([], [add] * 11, [add, "x"], [add, [add]]):
            status, _, answer = send(bad)
            assert status == 400 and answer["errors"] and count() == 42, (bad, status, answer)
        assert len(send([first] * 10)[2]) == 10

        # Coercion and request errors keep their status per media type.
        for accept, expected in ((JSON, 200), (GRAPHQL, 400)):
            status, headers, answer = send({"query": READ, "variables": {"id": "one"}}, headers={"Accept": accept})
            assert status == expected and answer["errors"] and "data" not in answer, (status, answer)
            assert headers.get_content_type() == accept, headers
        # What is wrong with the HTTP request is a GraphQL error all the same.
        for sent, headers, method, expected, code in (
                (first, {"Content-Type": "text/plain"}, "POST", 415, "unsupported-media-type"), (first, {"Accept": "text/html"}, "POST", 406, "not-acceptable"),
                (gzip.compress(json.dumps(first).encode()), {"Content-Encoding": "gzip"}, "POST", 415, "unsupported-media-type"),
                (b'{"query"', {}, "POST", 400, "invalid-json"), (b"", {}, "POST", 400, "invalid-json"), (b"3", {}, "POST", 400, "parse-failed"),
                (None, {}, "PUT", 405, "method-not-allowed")):
            status, found, answer = send(sent, headers=headers, method=method)
            assert status == expected and list(answer) == ["errors"], (sent, status, answer)
            assert answer["errors"][0]["extensions"] == {"path": "$", "code": code} and message(answer), (sent, answer)
        assert send(first, headers={"Content-Encoding": "identity"})[0] == 200

        # Large answers are compressed for clients that ask; all vary and none
        # are stored.
        plain = send({"query": ALL})
        assert plain[1]["Content-Encoding"] is None and len(json.dumps(plain[2])) > 1024
        for accept, compressed in (("gzip", True), ("br, gzip;q=0.5", True), ("*", True),
                                   ("gzip;q=0", False), ("br", False), ("*, gzip;q=0", False)):
            status, headers, answer = send({"query": ALL}, headers={"Accept-Encoding": accept})
            assert (headers["Content-Encoding"] == "gzip") == compressed and answer == plain[2], (accept, headers)
            assert headers["Cache-Control"] == "no-store" and "Accept-Encoding" in headers["Vary"], headers
        small = send(first, headers={"Accept-Encoding": "gzip"})
        assert small[1]["Content-Encoding"] is None, small[1]
        status, headers, answers = send([{"query": ALL}] * 2, headers={"Accept-Encoding": "gzip"})
        assert headers["Content-Encoding"] == "gzip" and answers[1] == plain[2], headers

        # Once a batch has answered as much as one request may, the rest of it
        # does not run, so a write there cannot go unreported.
        listen = serve(PG_GQL_MAX_RESULT_BYTES="4096")
        big = {"query": ALL}
        assert len(data(big)["todo"]) == 42
        status, _, answers = send([big, big, big, {"query": ADD, "variables": {"id": 104}}])
        assert status == 200 and all("data" in answer for answer in answers[:3]), answers[:3]
        assert "not run" in message(answers[3]) and "data" not in answers[3] and count() == 42, answers[3]

        # A read over the page limits says so, and never answers a part of it.
        # What a request may write is a limit of its own.
        listen = serve(PG_GQL_MAX_ROWS="20", PG_GQL_MAX_WRITTEN_ROWS="30")
        assert len(data({"query": "{ todo(limit: 20) { id } }"})["todo"]) == 20
        for media in (JSON, GRAPHQL):
            _, _, answer = send(big, headers={"Accept": media})
            assert "over 20 rows" in message(answer) and "smaller page" in message(answer), answer
            assert answer["errors"][0]["extensions"]["code"] == "result-too-large" and not answer.get("data"), answer

        def add(first, number):
            rows = ",".join(f"{{id: {i}}}" for i in range(first, first + number))
            return send({"query": f"mutation {{ insert_todo(objects: [{rows}]) {{ affected_rows }} }}"})[2]

        assert add(1000, 30)["data"]["insert_todo"]["affected_rows"] == 30
        answer = add(2000, 31)
        assert "over 30 rows written" in message(answer) and count() == 72, answer
        psql("DELETE FROM todo WHERE id >= 1000")

        # So is what it may send: 1 MB with no setting. All of it arrives.
        store = "mutation ($id: Int!, $title: String!) { insert_todo_one(object: {id: $id, title: $title}) { title } }"

        def sized(number, size):
            empty = len(json.dumps({"query": store, "variables": {"id": number, "title": ""}}))
            title = "".join(chr(97 + n % 26) for n in range(size - empty))
            return title, send({"query": store, "variables": {"id": number, "title": title}})

        for limit, settings in ((1048576, {}), (3000000, {"PG_GQL_MAX_REQUEST_BYTES": "3000000"})):
            listen = serve(**settings)
            title, (status, _, answer) = sized(1000, limit)
            assert status == 200 and answer["data"]["insert_todo_one"]["title"] == title, (limit, status, str(answer)[:300])
            assert sized(1001, limit + 1)[1][0] == 413 and count() == 43, limit
            psql("DELETE FROM todo WHERE id >= 1000")

        # Nor more values than PostgreSQL takes at once, in the body or in what is
        # made of it. A list is one of them, however long. The connection is none
        # the worse, and the text is for text.
        listen = serve(PG_GQL_POOL_SIZE="1")
        among = "query ($i: [Int!]!) { todo(where: {_and: [{id: {_in: $i}}, {id: {_in: $i}}]}, limit: 1) { id } }"
        assert len(data({"query": among, "variables": {"i": [1] * 60000}})["todo"]) == 1
        either = "query ($w: [todo_bool_exp!]!) { todo(where: {_and: [{_or: $w}, {_or: $w}, {_or: $w}, {_or: $w}]}, limit: 1) { id } }"
        assert len(data({"query": either, "variables": {"w": [{"id": {"_eq": 1}}] * 1000}})["todo"]) == 1
        backend = "SELECT string_agg(pid::text, ',') FROM pg_stat_activity WHERE application_name LIKE 'pg-gql%'"
        held = psql(backend)
        _, _, answer = send({"query": either, "variables": {"w": [{"id": {"_eq": 1}}] * 16500}})
        assert "over 65535 values in one statement" in message(answer) and psql(backend) == held, answer
        status, _, answer = send({"query": among, "variables": {"i": [1] * 70000}})
        assert status == 413 and "over 65535 values" in message(answer) and answer["errors"][0]["extensions"]["code"] == "body-too-large", (status, answer)
        for depth in (3, 60000):
            deep = ('{"query": %s, "variables": {"i": %s1%s}}' % (json.dumps(among), "[" * depth, "]" * depth)).encode()
            status, _, answer = send(deep)
            assert status == 200 and "expected a 32-bit integer for type 'Int', but found a list" in message(answer), (depth, answer)
        assert send({"query": among, "variables": {"i": 1, "x": "[,{" * 100000}})[0] == 200
        _, _, answer = send({"query": "{ todo(where: {id: {_in: [%s]}}) { id } }" % ("1," * 40000)})
        assert "as variables" in message(answer), answer
        long = {"query": "{ todo(where: {id: {_in: [%s]}}) { id } }" % ("1," * 15000)}
        assert len(send([long, long])[2]) == 2 and "as variables" in message(send([long, long, long])[2])

        # With no setting, 5,000 rows and 5 MB. The database keeps what is over.
        listen = serve()
        psql("INSERT INTO todo SELECT n, 2, 'x', false FROM generate_series(10001, 15001) n")
        two = {"x-hasura-user-id": "2"}
        assert len(data({"query": "{ todo(limit: 5000) { id } }"}, headers=two)["todo"]) == 5000
        assert "over 5000 rows" in message(send(big, headers=two)[2])
        psql("UPDATE todo SET title = repeat('x', 1100) WHERE user_id = 2")
        assert "5242880 bytes" in message(send({"query": "{ todo(limit: 5000) { title } }"}, headers=two)[2])
        assert len(data({"query": "{ todo(limit: 4000) { title } }"}, headers=two)["todo"]) == 4000
        # Root fields share both.
        halves = "{ a: todo(limit: 2400) { title } b: todo(limit: 2400) { title } }"
        assert "5242880 bytes" in message(send({"query": halves}, headers=two)[2])
        assert len(data({"query": halves.replace("2400", "2000")}, headers=two)["b"]) == 2000
        # A write that only counts its rows is held to neither.
        admin = {"x-hasura-role": None, "x-hasura-user-id": None}
        many = "mutation { update_todo(where: {user_id: {_eq: 2}}, _set: {done: true}) { affected_rows } }"
        assert data({"query": many}, headers=admin)["update_todo"]["affected_rows"] == 5001
        psql("DELETE FROM todo WHERE user_id = 2")

        # A failed field answers null where the schema allows it, and takes
        # the whole data with it where it does not.
        psql("DROP TABLE gone")
        admin = {"x-hasura-role": None, "x-hasura-user-id": None}
        status, _, answer = send({"query": "{ z: __typename gone_by_pk(id: 1) { id } a: todo_by_pk(id: 1) { title id } }"},
                                 headers=admin)
        assert list(answer["data"]) == ["z", "gone_by_pk", "a"] and answer["data"]["gone_by_pk"] is None, answer
        assert list(answer["data"]["a"]) == ["title", "id"] and answer["errors"][0]["path"] == ["gone_by_pk"], answer
        status, _, answer = send({"query": "{ gone { id } a: todo_by_pk(id: 1) { id } }"}, headers=admin)
        assert answer["data"] is None and answer["errors"][0]["path"] == ["gone"], answer

        # A batch cannot borrow an identity or a role the request lacks.
        status, _, answer = send([first], headers={"x-hasura-admin-secret": "wrong"})
        assert status == 401, (status, answer)
    print("graphql http e2e passed")


if __name__ == "__main__":
    main()
