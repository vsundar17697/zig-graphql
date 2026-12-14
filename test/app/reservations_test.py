"""G1.09/G1.10: the example application, built from public packages, against a
disposable database. Run by scripts/app-test.sh."""
import contextlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from pathlib import Path
from urllib.error import URLError
from urllib.request import Request, urlopen

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from bind import bind  # noqa: E402
from relay import Relay  # noqa: E402
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "replay"))
import replay  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "examples/reservations"
# A server keeps revisions beside its metadata file, so it gets a copy.
SCRATCH = Path(tempfile.mkdtemp())
METADATA = shutil.copy(APP / "project/metadata.json", SCRATCH)
SECRET = "app-test-admin"
HOST = os.environ.get("PGGQL_TEST_HOST", "127.0.0.1")
PORT = os.environ.get("PGGQL_TEST_PORT", "55432")
DATABASE = f"pggql_app_{os.getpid()}"


def psql(database, *arguments):
    return subprocess.run(
        ["psql", "-XAt", "-v", "ON_ERROR_STOP=1", "-h", HOST, "-p", PORT, "-U", "pggql",
         "-d", database, *arguments],
        env={**os.environ, "PGPASSWORD": "pggql"}, check=True, text=True,
        stdout=subprocess.PIPE).stdout.strip()


def sql(statement):
    return psql(DATABASE, "-c", statement)


def serve(binary, log, **extra):
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    env = {key: value for key, value in os.environ.items() if not key.startswith("PG_GQL_")}
    env.update(PG_GQL_DB_HOST=HOST, PG_GQL_DB_PORT=PORT, PG_GQL_DB_USER="pggql",
               PG_GQL_DB_PASSWORD="pggql", PG_GQL_DB_NAME=DATABASE, PG_GQL_ADMIN_SECRET=SECRET,
               PG_GQL_METADATA_FILE=METADATA, PG_GQL_LISTEN_PORT=str(port))
    env.update(extra)
    process = subprocess.Popen([binary], env=env, stdout=log, stderr=log)
    deadline = time.monotonic() + 10
    while True:
        try:
            urlopen(f"http://127.0.0.1:{port}/healthz", timeout=1).close()
            return process, port
        except (URLError, ConnectionError):
            assert process.poll() is None and time.monotonic() < deadline, "server not ready"
            time.sleep(0.05)


def graphql(port, query, role="member", user=7, variables=None, headers=None):
    head = {"Content-Type": "application/json", "x-hasura-admin-secret": SECRET}
    if role:
        head["x-hasura-role"] = role
    if user is not None:
        head["x-hasura-user-id"] = str(user)
    head.update(headers or {})
    request = Request(f"http://127.0.0.1:{port}/v1/graphql",
                      json.dumps({"query": query, "variables": variables}).encode(), head)
    try:
        with urlopen(request, timeout=10) as response:
            return json.load(response)
    except URLError as error:
        return json.load(error)


def reserve(seat, quantity=1, alias="r"):
    return f"{alias}: reserveSeat(seat_id: {seat}, quantity: {quantity}) {{ reservation_id __typename }}"


def counts():
    return sql("SELECT (SELECT count(*) FROM reservation), (SELECT count(*) FROM reservation_event),"
               " (SELECT sum(available) FROM seat)")


def code(response):
    return response["errors"][0].get("extensions", {}).get("code")


def rest(port, method, path, body=None, role="member", user=7, content_type="application/json", key=None,
         headers=None):
    head = {"x-hasura-admin-secret": SECRET, "x-hasura-role": role, "x-hasura-user-id": str(user), **(headers or {})}
    # Every POST carries a key; `key=False` leaves it out.
    if method == "POST" and key is not False:
        head["Idempotency-Key"] = str(uuid.uuid4()) if key is None else key
    data = None
    if body is not None:
        head["Content-Type"] = content_type
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
    request = Request(f"http://127.0.0.1:{port}{path}", data, head, method=method)
    try:
        with urlopen(request, timeout=10) as response:
            return response.status, dict(response.headers), json.load(response)
    except URLError as error:
        return error.code, dict(error.headers), json.load(error)


def check_rest(port, stock_port):
    """The same operations over REST: one policy, one set of effects."""
    sql("INSERT INTO seat VALUES (7, 1)")
    availability = "/api/v1/availability?seat_id=7"
    reservations = "/api/v1/reservations"
    before = counts()
    assert rest(port, "GET", availability, role="viewer")[::2] == (200, {"available": 1})
    assert graphql(port, "{ seatAvailability(seat_id: 7) { available } }", role="viewer")["data"] == {
        "seatAvailability": {"available": 1}}

    status, _, body = rest(port, "POST", reservations, {"seat_id": 7, "quantity": 1}, role="viewer")
    assert status == 403 and body["code"] == "forbidden", body
    for body, expected in (({"seat_id": 7}, 422), ({"seat_id": "7", "quantity": 1}, 422),
                           ({"seat_id": 7, "quantity": 1, "user_id": 1}, 422), (b"{", 400), ([1], 400)):
        assert rest(port, "POST", reservations, body)[0] == expected, body
    assert rest(port, "POST", reservations, {"seat_id": 7, "quantity": 1}, content_type="text/plain")[0] == 415
    assert rest(port, "GET", "/api/v1/availability?seat_id=7&seat_id=7")[0] == 400
    assert rest(port, "GET", "/api/v1/availability?seat_id=x")[0] == 400
    # A write is never reachable by GET.
    status, headers, _ = rest(port, "GET", reservations)
    assert status == 405 and headers["allow"] == "POST, OPTIONS", (status, headers)
    assert counts() == before

    status, headers, body = rest(port, "POST", reservations, {"seat_id": 7, "quantity": 1})
    assert status == 201 and set(body) == {"reservation_id"}, (status, body)
    status, headers, body = rest(port, "POST", reservations, {"seat_id": 7, "quantity": 1})
    assert status == 409 and body["code"] == "seat_taken", (status, body)
    assert headers["content-type"] == "application/problem+json"
    assert body["requestId"] == headers["x-request-id"]
    # One winner across both transports, with the same code and effects.
    assert code(graphql(port, f"mutation {{ {reserve(7)} }}")) == "seat_taken"
    assert rest(port, "GET", availability)[2] == {"available": 0}
    status, _, body = rest(port, "GET", "/api/v1/availability?seat_id=999")
    assert status == 409 and body["code"] == "unknown_seat", (status, body)
    # Unregistered in the stock server.
    assert rest(stock_port, "GET", availability)[0] == 404


def check(port, stock_port):
    # One seat, two racing members: one wins, one gets a domain conflict.
    sql("INSERT INTO seat VALUES (1, 1), (2, 5), (3, 1)")
    results = [None, None]

    def race(index):
        results[index] = graphql(port, f"mutation {{ {reserve(1)} }}", user=10 + index)

    # A lock holds both callers inside their transactions before either proceeds.
    holder = subprocess.Popen(
        ["psql", "-X", "-h", HOST, "-p", PORT, "-U", "pggql", "-d", DATABASE],
        env={**os.environ, "PGPASSWORD": "pggql"}, stdin=subprocess.PIPE,
        stdout=subprocess.DEVNULL, text=True)
    holder.stdin.write("BEGIN; SELECT * FROM seat WHERE seat_id = 1 FOR UPDATE;\n")
    holder.stdin.flush()
    threads = [threading.Thread(target=race, args=(index,)) for index in range(2)]
    deadline = time.monotonic() + 10
    while int(sql("SELECT count(*) FROM pg_locks WHERE locktype = 'relation' AND relation = 'seat'::regclass"
                  " AND mode = 'RowShareLock'") or 0) == 0:
        assert time.monotonic() < deadline
        time.sleep(0.02)
    for thread in threads:
        thread.start()
    while int(sql("SELECT count(*) FROM pg_stat_activity WHERE datname = current_database()"
                  " AND wait_event_type = 'Lock' AND query LIKE 'UPDATE seat%'")) < 2:
        assert time.monotonic() < deadline, "callers never contended"
        time.sleep(0.02)
    holder.communicate("COMMIT;\n", timeout=10)
    for thread in threads:
        thread.join()
    won = [r for r in results if "errors" not in r]
    lost = [r for r in results if "errors" in r]
    assert len(won) == 1 and len(lost) == 1 and code(lost[0]) == "seat_taken", results
    assert won[0]["data"]["r"]["__typename"] == "reserveSeat_result", won
    assert counts() == "1|1|6", counts()

    # The command's result is a row the member can then read, and only they can.
    reservation = won[0]["data"]["r"]["reservation_id"]
    winner = int(sql("SELECT user_id FROM reservation"))
    query = "{ reservation { reservation_id } }"
    assert graphql(port, query, user=winner)["data"]["reservation"] == [{"reservation_id": reservation}]
    assert graphql(port, query, user=99)["data"]["reservation"] == []

    # A later root failing rolls the earlier command and its event back.
    failed = graphql(port, f"mutation {{ {reserve(2, alias='a')} {reserve(1, alias='b')} }}")
    assert code(failed) == "seat_taken" and counts() == "1|1|6", (failed, counts())
    assert code(graphql(port, f"mutation {{ {reserve(2, 9)} }}")) == "invalid_quantity"

    # Nobody else can call it, and no generated write goes around it.
    for denied in (
        graphql(port, f"mutation {{ {reserve(2)} }}", role="viewer"),
        graphql(port, f"mutation {{ {reserve(2)} }}", role="stranger"),
        graphql(port, "mutation { update_seat(where: {}, _set: {available: 99}) { affected_rows } }"),
        graphql(port, "mutation { insert_reservation(objects: [{seat_id: 2, user_id: 7, quantity: 1}]) { affected_rows } }"),
        graphql(port, "mutation { reserveSeat(seat_id: 2) { reservation_id } }"),
        graphql(port, 'mutation { reserveSeat(seat_id: "2", quantity: 1) { reservation_id } }'),
        graphql(port, "mutation { reserveSeat(seat_id: 2, quantity: 1) { user_id } }"),
    ):
        assert denied.get("errors"), denied
    assert code(graphql(port, f"mutation {{ {reserve(2)} }}", user=None)) == "user_required"
    assert counts() == "1|1|6", counts()

    # Variables work, and the command is discoverable only by those who may call it.
    ok = graphql(port, "mutation($s: Int!, $q: Int!) { reserveSeat(seat_id: $s, quantity: $q) { reservation_id } }",
                 variables={"s": 2, "q": 2})
    assert "errors" not in ok and counts() == "2|2|4", (ok, counts())
    fields = '{ __schema { mutationType { fields { name } } } }'
    assert "reserveSeat" in json.dumps(graphql(port, fields))
    assert "reserveSeat" not in json.dumps(graphql(port, fields, role="viewer"))

    # A database failure inside the command fails the whole request.
    sql("ALTER TABLE reservation_event ADD CONSTRAINT refuse CHECK (kind <> 'reserved') NOT VALID")
    assert graphql(port, f"mutation {{ {reserve(3)} }}").get("errors")
    sql("ALTER TABLE reservation_event DROP CONSTRAINT refuse")
    assert counts() == "2|2|4", counts()
    # One pooled connection is enough: a command never takes a second.
    assert "errors" not in graphql(port, f"mutation {{ {reserve(3)} }}")

    # The stock server is the same packages with nothing registered.
    assert graphql(stock_port, f"mutation {{ {reserve(2)} }}").get("errors")
    assert graphql(stock_port, "{ seat { seat_id } }")["data"]["seat"]


def raw(port, method, path, body=None, headers=None):
    """Status, headers and bytes, for answers that are not a JSON object."""
    head = {"x-hasura-admin-secret": SECRET, "x-hasura-role": "member", "x-hasura-user-id": "7", **(headers or {})}
    request = Request(f"http://127.0.0.1:{port}{path}", body, head, method=method)
    try:
        with urlopen(request, timeout=10) as response:
            return response.status, {k.lower(): v for k, v in response.headers.items()}, response.read()
    except URLError as error:
        return error.code, {k.lower(): v for k, v in error.headers.items()}, error.read()


def generated_client(port, management):
    """One function per operation, made from the server's own description."""
    request = Request(f"http://127.0.0.1:{management}/operations", headers={"x-hasura-admin-secret": SECRET})
    with urlopen(request, timeout=10) as response:
        described = json.load(response)

    def bind(operation):
        binding = operation["rest"]

        def call(**arguments):
            path = binding["path"]
            for name in [a["name"] for a in operation["arguments"] if "{" + a["name"] + "}" in path]:
                path = path.replace("{" + name + "}", str(arguments.pop(name)))
            if binding["method"] == "GET" and arguments:
                path += "?" + "&".join(f"{k}={v}" for k, v in arguments.items())
            status, headers, body = rest(port, binding["method"], path,
                                         arguments if binding["method"] == "POST" else None)

            assert status < 300 or "code" in body, body
            if status < 300:
                assert status == binding["status"], (operation["id"], status, body)
                assert sorted(body) == sorted(operation["result"]), (operation["id"], body)
            return status, {k.lower(): v for k, v in headers.items()}, body
        return call

    return {operation["id"]: bind(operation) for operation in described if operation["rest"]}


def check_native(port, management):
    """G3.16: resources and commands behave as HTTP says."""
    sql("INSERT INTO seat VALUES (30, 3)")
    client = generated_client(port, management)
    assert set(client) == {"reserveSeat", "seatAvailability", "getReservation", "changeReservation"}
    assert client["seatAvailability"](seat_id=30)[2] == {"available": 3}
    status, headers, made = client["reserveSeat"](seat_id=30, quantity=2)
    assert status == 201
    where = headers["location"]
    assert where == f"/api/v1/reservations/{made['reservation_id']}", headers
    assert rest(port, "GET", where)[::2] == (200, {"seat_id": 30, "quantity": 2})
    assert client["getReservation"](reservation_id=made["reservation_id"])[2] == {"seat_id": 30, "quantity": 2}

    # Hidden and missing are one answer.
    hidden, missing = rest(port, "GET", where, user=8), rest(port, "GET", "/api/v1/reservations/999999")
    for status, headers, body in (hidden, missing):
        assert status == 404 and body["code"] == "not_found", (status, body)
        assert headers["content-type"] == "application/problem+json"
    assert {k: v for k, v in hidden[2].items() if k != "requestId"} == {k: v for k, v in missing[2].items() if k != "requestId"}
    assert rest(port, "GET", "/api/v1/nothing")[2]["code"] == "not_found"

    # HEAD is the GET without its body.
    get, head = raw(port, "GET", where), raw(port, "HEAD", where)
    assert head[0] == 200 and head[2] == b"" and head[1]["content-length"] == str(len(get[2])), (get, head)
    assert head[1]["content-type"] == get[1]["content-type"] == "application/json"

    # What a path takes is told to whoever asks, and to whoever guesses wrong.
    for path, allowed in ((where, "GET, HEAD, PUT, OPTIONS"), ("/api/v1/reservations", "POST, OPTIONS")):
        status, headers, _ = raw(port, "OPTIONS", path)
        assert status == 204 and headers["allow"] == headers["access-control-allow-methods"] == allowed, (path, headers)
        status, headers, body = raw(port, "PATCH", path)
        assert status == 405 and headers["allow"] == allowed, (path, status, headers)
        assert json.loads(body)["code"] == "method_not_allowed"

    # A browser on an allowed origin can read where the new resource is.
    status, headers, _ = raw(port, "GET", where, headers={"Origin": "http://app.test"})
    assert status == 200 and headers["access-control-allow-origin"] == "http://app.test", headers
    assert "location" in headers["access-control-expose-headers"]
    assert raw(port, "GET", where, headers={"Origin": "http://elsewhere.test"})[0] == 403

    # An answer the caller cannot read commits nothing.
    before = counts()
    post = {"Content-Type": "application/json", "Idempotency-Key": "accept-1"}
    body = b'{"seat_id": 30, "quantity": 1}'
    for accept in ("text/html", "application/json;q=0"):
        status, _, problem = raw(port, "POST", "/api/v1/reservations", body, {**post, "Accept": accept})
        assert status == 406 and json.loads(problem)["code"] == "not_acceptable", (accept, status, problem)
    assert counts() == before
    for accept in ("application/*;q=0.5, text/html", "*/*"):
        assert raw(port, "GET", where, headers={"Accept": accept})[0] == 200

    for sent, status, code_ in (
            (b'{"seat_id": 30}', 422, "invalid_arguments"),
            (b'{"seat_id": 30, "seat_id": 30, "quantity": 1}', 400, "invalid_json"),
            (b'{"seat_id": 30,', 400, "invalid_json")):
        got = raw(port, "POST", "/api/v1/reservations", sent, {**post, "Idempotency-Key": str(uuid.uuid4())})
        assert (got[0], json.loads(got[2])["code"]) == (status, code_), (sent, got)
        assert got[1]["content-type"] == "application/problem+json"
    status, headers, problem = raw(port, "POST", "/api/v1/reservations", body, {**post, "Content-Type": "text/plain"})
    assert status == 415 and json.loads(problem)["code"] == "unsupported_media_type"
    assert counts() == before
    for path in ("/api/v1/reservations/abc", "/api/v1/reservations/1%2F2",
                 where + "?reservation_id=1", "/api/v1/availability?seat_id=30&extra=1"):
        assert rest(port, "GET", path)[0] == 400, path
    status, headers, _ = raw(port, "GET", where, headers={"x-hasura-admin-secret": "wrong"})
    assert status == 401 and headers["www-authenticate"] == "Bearer", (status, headers)


def check_openapi(port, management):
    """G3.21: the typed commands as OpenAPI describes them, and as they behave."""
    def document(role=""):
        request = Request(f"http://127.0.0.1:{management}/openapi{role}", headers={"x-hasura-admin-secret": SECRET})
        with urlopen(request, timeout=10) as response:
            return json.load(response)

    spec = document()
    operations = {(method, path): op for path, item in spec["paths"].items() for method, op in item.items()}
    assert set(operations) == {("post", "/api/v1/reservations"), ("get", "/api/v1/availability"),
                               ("get", "/api/v1/reservations/{reservation_id}"),
                               ("put", "/api/v1/reservations/{reservation_id}")}, set(operations)
    make = operations[("post", "/api/v1/reservations")]
    body = make["requestBody"]["content"]["application/json"]["schema"]
    assert make["operationId"] == "reserveSeat" and body["additionalProperties"] is False, make
    assert body["required"] == ["seat_id", "quantity"], body
    assert [p["name"] for p in make["parameters"]] == ["Idempotency-Key"] and "Location" in make["responses"]["201"]["headers"], make
    read = operations[("get", "/api/v1/reservations/{reservation_id}")]
    assert [(p["name"], p["in"], p["required"]) for p in read["parameters"]] == [
        ("reservation_id", "path", True), ("If-None-Match", "header", False)], read
    assert "304" in read["responses"] and "ETag" in read["responses"]["200"]["headers"], read
    change = operations[("put", "/api/v1/reservations/{reservation_id}")]
    assert [p["name"] for p in change["parameters"]] == ["reservation_id", "If-Match"], change
    assert {"412", "428"} <= set(change["responses"]), change
    # What it says of an answer is what an answer is.
    sql("INSERT INTO seat VALUES (31, 3)")
    status, _, made = rest(port, "POST", "/api/v1/reservations", {"seat_id": 31, "quantity": 1}, key="openapi-1")
    assert status == 201 and sorted(made) == sorted(make["responses"]["201"]["content"]["application/json"]["schema"]["required"]), made
    # A role sees the commands it may call.
    viewer = document("?role=viewer")
    assert ("/api/v1/reservations" not in viewer["paths"]) and viewer["info"]["x-role"] == "viewer", list(viewer["paths"])


def check_validators(port):
    """G3.17: revalidate reads, and let one of two writers replace a version."""
    sql("INSERT INTO seat VALUES (40, 6)")
    made = rest(port, "POST", "/api/v1/reservations", {"seat_id": 40, "quantity": 1})[2]["reservation_id"]
    where = f"/api/v1/reservations/{made}"
    seats = lambda: sql("SELECT available FROM seat WHERE seat_id = 40")

    status, headers, body = raw(port, "GET", where)
    tag = headers["etag"]
    assert status == 200 and tag.startswith('"') and headers["cache-control"] == "private, no-cache", headers
    length = str(len(body))
    assert "Authorization" in headers["vary"] and "X-Hasura-User-Id" in headers["vary"], headers
    # A weak or listed tag revalidates a read; another does not.
    for held in (tag, "W/" + tag, f'"other", {tag}', "*"):
        status, headers, body = raw(port, "GET", where, headers={"If-None-Match": held, "Accept-Encoding": "gzip"})
        assert status == 304 and body == b"" and headers["etag"] == tag, (held, status, headers, body)
        assert headers["content-length"] == length, headers
    # The connection is still good for another request after a bodiless answer.
    head = (f"GET {where} HTTP/1.1\r\nHost: 127.0.0.1\r\nx-hasura-admin-secret: {SECRET}\r\n"
            "x-hasura-role: member\r\nx-hasura-user-id: 7\r\n")
    with socket.create_connection(("127.0.0.1", port), timeout=10) as kept:
        kept.sendall((head + f"If-None-Match: {tag}\r\n\r\n" + head + "Connection: close\r\n\r\n").encode())
        answers = b"".join(iter(lambda: kept.recv(4096), b""))
    assert answers.startswith(b"HTTP/1.1 304 ") and answers.count(b"HTTP/1.1 200 ") == 1, answers
    assert answers.count(b'"seat_id"') == 1, answers
    assert raw(port, "HEAD", where, headers={"If-None-Match": tag})[0] == 304
    assert raw(port, "GET", where, headers={"If-None-Match": '"other"'})[0] == 200
    # Holding the tag is no permission: another user or role is asked again.
    for head, expected in (({"x-hasura-user-id": "8"}, 404), ({"x-hasura-role": "viewer"}, 403),
                           ({"x-hasura-admin-secret": "wrong"}, 401)):
        status, headers, body = raw(port, "GET", where, headers={**head, "If-None-Match": tag})
        assert status == expected and "etag" not in headers and b"seat_id" not in body, (head, status, body)
    # Reads that declare no validator are still not to be stored.
    assert raw(port, "GET", "/api/v1/availability?seat_id=40")[1]["cache-control"] == "no-store"

    def put(quantity, match, user="7"):
        head = {"Content-Type": "application/json", "x-hasura-user-id": user}
        if match:
            head["If-Match"] = match
        status, _, body = raw(port, "PUT", where, json.dumps({"quantity": quantity}).encode(), head)
        return status, json.loads(body)

    assert put(2, None)[0] == 428 and put(2, None)[1]["code"] == "precondition_required"
    for stale in ('"other"', "W/" + tag):
        status, body = put(2, stale)
        assert status == 412 and body["code"] == "precondition_failed", (stale, status, body)
    assert put(2, tag, user="8")[0] == 404
    assert seats() == "5"

    # Two writers who read one version: the second waits for the row, then loses.
    holder = subprocess.Popen(
        ["psql", "-X", "-h", HOST, "-p", PORT, "-U", "pggql", "-d", DATABASE],
        env={**os.environ, "PGPASSWORD": "pggql"}, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, text=True)
    holder.stdin.write(f"BEGIN; SELECT * FROM reservation WHERE reservation_id = {made} FOR UPDATE;\n")
    holder.stdin.flush()
    wait_for(lambda: sql("SELECT count(*) FROM pg_stat_activity WHERE datname = current_database()"
                         " AND state = 'idle in transaction'") == "1")
    results = []
    threads = [threading.Thread(target=lambda q=quantity: results.append((q, put(q, tag)))) for quantity in (2, 3)]
    for thread in threads:
        thread.start()
    wait_for(lambda: lock_waiters() == 2)
    holder.communicate("COMMIT;\n", timeout=10)
    for thread in threads:
        thread.join()
    assert sorted(status for _, (status, _) in results) == [200, 412], results
    winner = next(quantity for quantity, (status, _) in results if status == 200)
    assert seats() == str(6 - winner)
    status, headers, body = raw(port, "GET", where, headers={"If-None-Match": tag})
    assert status == 200 and json.loads(body)["quantity"] == winner and headers["etag"] != tag, (status, body)
    assert put(1, tag)[0] == 412 and put(1, headers["etag"])[0] == 200 and seats() == "5"


def lock_waiters():
    return int(sql("SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'"))


def hold_seat(seat):
    """Returns a release function. Until then writes to the seat wait."""
    holder = subprocess.Popen(
        ["psql", "-X", "-h", HOST, "-p", PORT, "-U", "pggql", "-d", DATABASE],
        env={**os.environ, "PGPASSWORD": "pggql"}, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, text=True)
    holder.stdin.write(f"BEGIN; SELECT * FROM seat WHERE seat_id = {seat} FOR UPDATE;\n")
    holder.stdin.flush()
    wait_for(lambda: int(sql("SELECT count(*) FROM pg_stat_activity WHERE datname = current_database()"
                             " AND state = 'idle in transaction'")) == 1)
    return lambda: holder.communicate("COMMIT;\n", timeout=10)


def wait_for(condition):
    deadline = time.monotonic() + 10
    while not condition():
        assert time.monotonic() < deadline, "timed out"
        time.sleep(0.02)


def check_retries(port, binary):
    """G3.18: one key is one effect, over either transport."""
    sql("INSERT INTO seat VALUES (20, 5), (21, 5), (22, 5), (23, 0)")
    path = "/api/v1/reservations"
    body = {"seat_id": 20, "quantity": 1}
    held = lambda: int(sql("SELECT count(*) FROM reservation WHERE seat_id = 20"))
    keyed = lambda key: {"Idempotency-Key": key}
    mutation = f"mutation {{ {reserve(20)} }}"

    # REST and GraphQL race for one key: the second waits for the first's commit.
    release = hold_seat(20)
    results = {}
    threads = [threading.Thread(target=lambda: results.update(rest=rest(port, "POST", path, body, key="race-1"))),
               threading.Thread(target=lambda: results.update(graphql=graphql(port, mutation, headers=keyed("race-1"))))]
    for thread in threads:
        thread.start()
    wait_for(lambda: lock_waiters() == 2)
    release()
    for thread in threads:
        thread.join()
    status, _, answer = results["rest"]
    assert status == 201, results
    reservation = answer["reservation_id"]
    assert results["graphql"]["data"]["r"]["reservation_id"] == reservation, results
    assert held() == 1

    # A replay answers as the first did, and may select other fields.
    assert rest(port, "POST", path, body, key="race-1")[::2] == (201, {"reservation_id": reservation})
    assert graphql(port, mutation, headers=keyed("race-1"))["data"]["r"] == {
        "reservation_id": reservation, "__typename": "reserveSeat_result"}
    assert held() == 1

    # Another input under the same key is refused on both.
    status, _, answer = rest(port, "POST", path, {"seat_id": 20, "quantity": 2}, key="race-1")
    assert status == 409 and answer["code"] == "idempotency_key_reused", (status, answer)
    assert code(graphql(port, f"mutation {{ {reserve(21)} }}", headers=keyed("race-1"))) == "idempotency_key_reused"

    # Grants are checked again before a replay, and keys are per user.
    status, _, answer = rest(port, "POST", path, body, role="viewer", key="race-1")
    assert status == 403 and "reservation_id" not in answer, (status, answer)
    other = rest(port, "POST", path, body, user=8, key="race-1")
    assert other[0] == 201 and other[2]["reservation_id"] != reservation, other
    assert held() == 2

    # The caller goes away before the answer; asking again finds the one commit.
    release = hold_seat(20)
    payload = json.dumps(body).encode()
    with socket.create_connection(("127.0.0.1", port)) as lost:
        lost.sendall((f"POST {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\n"
                      f"x-hasura-admin-secret: {SECRET}\r\nx-hasura-role: member\r\nx-hasura-user-id: 7\r\n"
                      f"Idempotency-Key: lost-1\r\nContent-Length: {len(payload)}\r\n\r\n").encode() + payload)
        wait_for(lambda: lock_waiters() == 1)
    release()
    wait_for(lambda: held() == 3)
    status, _, answer = rest(port, "POST", path, body, key="lost-1")
    assert status == 201 and held() == 3, (status, answer)

    # A duplicate that outlasts its deadline is told to try again, and can.
    with open(os.devnull, "w") as log:
        hasty, hasty_port = serve(binary, log, PG_GQL_REQUEST_TIMEOUT_MS="1000")
    try:
        release = hold_seat(20)
        first = threading.Thread(target=lambda: results.update(first=rest(port, "POST", path, body, key="slow-1")))
        first.start()
        wait_for(lambda: lock_waiters() == 1)
        status, _, answer = rest(hasty_port, "POST", path, body, key="slow-1")
        assert status == 503 and answer["code"] == "deadline_exceeded", (status, answer)
        release()
        first.join()
        assert results["first"][0] == 201 and held() == 4, results
        assert rest(hasty_port, "POST", path, body, key="slow-1")[2] == results["first"][2] and held() == 4
    finally:
        hasty.terminate()
        hasty.wait(timeout=5)

    # A refused command leaves no receipt, so the same key can succeed later.
    full = {"seat_id": 23, "quantity": 1}
    assert rest(port, "POST", path, full, key="later-1")[0] == 409
    sql("UPDATE seat SET available = 1 WHERE seat_id = 23")
    assert rest(port, "POST", path, full, key="later-1")[0] == 201

    # Past retention the command runs again, and only its own rules protect it.
    once = {"seat_id": 23, "quantity": 1}
    sql("UPDATE pggql_control.receipt SET expires_at = now() - interval '1 second' WHERE key = 'later-1'")
    status, _, answer = rest(port, "POST", path, once, key="later-1")
    assert status == 409 and answer["code"] == "seat_taken", (status, answer)
    sql("UPDATE seat SET available = 1 WHERE seat_id = 23")
    assert rest(port, "POST", path, once, key="later-1")[0] == 201
    assert int(sql("SELECT count(*) FROM reservation WHERE seat_id = 23")) == 2
    assert sql("SELECT expires_at > now() FROM pggql_control.receipt WHERE key = 'later-1'") == "t"

    # A key is required, well formed, and covers one command.
    assert rest(port, "POST", path, body, key=False)[2]["code"] == "idempotency_key_required"
    for bad in ("", "two words", "k" * 256):
        status, _, answer = rest(port, "POST", path, body, key=bad)
        assert status == 400 and answer["code"] == "invalid_idempotency_key", (bad, status, answer)
    for document in (f"mutation {{ {reserve(21, alias='a')} {reserve(22, alias='b')} }}",
                     "mutation { update_seat(where: {}, _set: {available: 99}) { affected_rows } }"):
        assert graphql(port, document, role=None, user=None, headers=keyed("wide-1")).get("errors"), document
    assert held() == 4 and int(sql("SELECT sum(available) FROM seat WHERE seat_id IN (21, 22)")) == 10


def deploy(database, migrate=True):
    """A new environment, made the way a release makes one: setup, then the migrations."""
    psql("pggql", "-c", f"CREATE DATABASE {database}")
    targets = SCRATCH / f"{database}.json"
    targets.write_text(json.dumps({"main": {"host": HOST, "port": int(PORT), "user": "pggql", "database": database}}))
    tenancy = str(APP / "project/tenancy.json")
    cli = lambda *arguments, expected=0: run_cli(expected, *arguments)
    cli("setup", tenancy, str(targets))
    if migrate:
        cli("migrate", tenancy, str(targets), str(APP / "migrations"))
    return lambda: subprocess.run(
        [str(ROOT / "zig-out/bin/pg-gql"), "migrations", tenancy, str(targets), str(APP / "migrations")],
        env={**os.environ, "PGPASSWORD": "pggql"}, capture_output=True, text=True, timeout=60).returncode


def run_cli(expected, *arguments):
    done = subprocess.run([str(ROOT / "zig-out/bin/pg-gql"), *arguments], env={**os.environ, "PGPASSWORD": "pggql"},
                          capture_output=True, text=True, timeout=60)
    assert done.returncode == expected, (arguments, done.stdout, done.stderr[-2000:])


def refused_to_start(binary, database, contract=None):
    env = {key: value for key, value in os.environ.items() if not key.startswith("PG_GQL_")}
    env.update(PG_GQL_DB_HOST=HOST, PG_GQL_DB_PORT=PORT, PG_GQL_DB_USER="pggql", PG_GQL_DB_PASSWORD="pggql",
               PG_GQL_DB_NAME=database, PG_GQL_ADMIN_SECRET=SECRET, PG_GQL_METADATA_FILE=METADATA,
               PG_GQL_LISTEN_PORT="0", **({"PG_GQL_CONTRACT": contract} if contract else {}))
    try:
        done = subprocess.run([binary], env=env, capture_output=True, text=True, timeout=20)
    except subprocess.TimeoutExpired:
        raise AssertionError(f"{binary} served {database}") from None
    assert done.returncode != 0, done.stderr[-2000:]
    return done.stderr


def pinned_contract(binary, log):
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        management = listener.getsockname()[1]
    process, _ = serve(binary, log, PG_GQL_MANAGEMENT_PORT=str(management))
    try:
        request = Request(f"http://127.0.0.1:{management}/revision", headers={"x-hasura-admin-secret": SECRET})
        with urlopen(request, timeout=10) as response:
            return json.load(response)["contract"]
    finally:
        process.terminate()
        process.wait(timeout=5)


def check_promotion(binary, stock, changed, log):
    """G3.15: the tested binary and its contract move to staging together."""
    contract = pinned_contract(binary, log)
    staging, behind, drifted = (f"{DATABASE}_{name}" for name in ("staging", "behind", "drifted"))
    created = []
    try:
        created.append(staging)
        assert deploy(staging)() == 0
        psql(staging, "-c", "INSERT INTO seat VALUES (1, 1), (2, 1)")
        path, body = "/api/v1/reservations", {"seat_id": 1, "quantity": 1}
        answers = []
        # The same file, the pin and only the environment's own settings; then a restart.
        for attempt in range(2):
            process, port = serve(binary, log, PG_GQL_DB_NAME=staging, PG_GQL_CONTRACT=contract)
            try:
                assert rest(port, "GET", "/api/v1/availability?seat_id=2")[2] == {"available": 1}
                answers.append(rest(port, "POST", path, body, key="release-1")[::2])
            finally:
                process.terminate()
                process.wait(timeout=5)
        # A request replayed after the restart finds the first commit.
        assert answers[0][0] == 201 and answers[1] == answers[0], answers
        assert psql(staging, "-c", "SELECT count(*) FROM reservation") == "1"

        # A binary without the handler, and one whose handler changed its contract.
        for other in (stock, changed):
            assert "IncompatibleContract" in refused_to_start(other, staging, contract), other

        # A database that missed the migration.
        created.append(behind)
        assert deploy(behind, migrate=False)() == 2
        refused_to_start(binary, behind, contract)

        # A database somebody altered by hand.
        created.append(drifted)
        assert deploy(drifted)() == 0
        psql(drifted, "-c", "ALTER TABLE seat ADD COLUMN note text")
        assert "IncompatibleContract" in refused_to_start(binary, drifted, contract)
    finally:
        for database in created:
            psql("pggql", "-c", f"DROP DATABASE {database} WITH (FORCE)")


def check_replicas(binary, log):
    """G6.09: one command has one effect whichever replica hears it, and access
    taken back or given again reaches both."""
    database = f"{DATABASE}_replicas"
    processes = []
    exported = {"first": set(), "second": set()}

    class Collector(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["content-length"])))
            for resource in body["resourceSpans"]:
                for scoped in resource["scopeSpans"]:
                    exported[self.path.split("/")[1]].update(span["traceId"] for span in scoped["spans"])
            self.send_response(200)
            self.send_header("content-length", "0")
            self.end_headers()

    collector = ThreadingHTTPServer(("127.0.0.1", 0), Collector)
    collector.daemon_threads = True
    threading.Thread(target=collector.serve_forever, daemon=True).start()
    try:
        deploy(database)
        psql(database, "-c", "INSERT INTO seat VALUES (1, 5), (2, 5)")
        replicas = []
        for name in ("first", "second"):
            metadata = os.path.join(SCRATCH, f"replica-{name}.json")
            shutil.copy(APP / "project/metadata.json", metadata)
            with socket.socket() as listener:
                listener.bind(("127.0.0.1", 0))
                management = listener.getsockname()[1]
            process, port = serve(binary, log, PG_GQL_DB_NAME=database, PG_GQL_METADATA_FILE=metadata,
                                  PG_GQL_MANAGEMENT_PORT=str(management), PG_GQL_SYNC_SECONDS="1",
                                  PG_GQL_OTLP_ENDPOINT=f"http://127.0.0.1:{collector.server_port}/{name}/v1/traces")
            processes.append(process)
            replicas.append((port, management))
        (a, manage_a), (b, manage_b) = replicas

        def manage(port, path, body=None):
            request = Request(f"http://127.0.0.1:{port}{path}", None if body is None else json.dumps(body).encode(),
                              {"x-hasura-admin-secret": SECRET, "content-type": "application/json"})
            with urlopen(request, timeout=20) as response:
                return json.load(response)

        def both():
            return [manage(port, "/revision") for port in (manage_a, manage_b)]

        def follow(revision):
            deadline = time.monotonic() + 20
            while [status["revision"] for status in both()] != [revision, revision]:
                assert time.monotonic() < deadline, both()
                time.sleep(0.2)

        def availability(port):
            return graphql(port, "{ seat(order_by: {seat_id: asc}) { available } }", role="viewer")

        def made():
            return psql(database, "-c", "SELECT count(*) FROM reservation")

        path, body = "/api/v1/reservations", {"seat_id": 1, "quantity": 1}
        first = rest(a, "POST", path, body, key="across-1")[::2]
        assert first[0] == 201 and rest(b, "POST", path, body, key="across-1")[::2] == first and made() == "1", first
        assert rest(b, "POST", path, {"seat_id": 2, "quantity": 1}, key="across-1")[0] == 409
        # Sent to both at once, as a client that gave up on one does.
        answers = []
        senders = [threading.Thread(target=lambda port=port: answers.append(rest(port, "POST", path, body, key="across-2")[::2]))
                   for port in (a, b)]
        for sender in senders:
            sender.start()
        for sender in senders:
            sender.join(timeout=30)
        assert len(answers) == 2 and answers[0] == answers[1] and answers[0][0] == 201 and made() == "2", answers

        # One caller's trace, followed through a retry answered elsewhere.
        trace = uuid.uuid4().hex
        traced = {"traceparent": f"00-{trace}-{'1' * 16}-01"}
        for port in (a, b):
            status, answered, _ = rest(port, "POST", path, body, key="across-2", headers=traced)
            assert status == 201 and answered.get("x-request-id") == trace and made() == "2", answered
        replay.wait(lambda: all(trace in seen for seen in exported.values()), "both replicas' spans")

        # One revision, one description of it.
        status_a, status_b = both()
        assert status_a["openapi"] == status_b["openapi"] and status_a["revision"] == status_b["revision"]
        original = json.loads(open(os.path.join(SCRATCH, "replica-first.json")).read())
        narrowed = json.loads(json.dumps(original))
        narrowed["roles"][1]["select"][0]["columns"] = ["seat_id"]
        applied = manage(manage_a, "/revision", {"expected": status_a["revision"], "metadata": narrowed, "allow_breaking": True})
        follow(applied["revision"])
        assert availability(b).get("errors") and availability(a).get("errors"), availability(b)
        described = [status["openapi"] for status in both()]
        assert described[0] == described[1]
        # A late retry under the newer revision still finds the first commit.
        assert rest(b, "POST", path, body, key="across-1")[::2] == first and made() == "2"

        # Rolled back from the other replica, both serve the earlier revision.
        manage(manage_b, "/revision", {"expected": applied["revision"], "metadata": original, "allow_breaking": True})
        follow(status_a["revision"])
        assert availability(a)["data"]["seat"] == [{"available": 3}, {"available": 5}], availability(a)
        assert [status["openapi"] for status in both()] == [status_a["openapi"]] * 2
    finally:
        for process in processes:
            process.terminate()
            process.wait(timeout=10)
        collector.shutdown()
        psql("pggql", "-c", f"DROP DATABASE IF EXISTS {database} WITH (FORCE)")


def check_failover(binary, log):
    """G6.10: writes under load, across a primary that drops off the network and
    a standby promoted in its place, have one effect each; the old primary is
    not written again; and connections nobody uses are given back."""
    password = uuid.uuid4().hex
    with contextlib.ExitStack() as scope:
        network = replay.docker("network", "create", f"pggql-failover-{os.getpid()}")
        scope.callback(replay.docker, "network", "rm", network)
        primary = replay.docker("run", "-d", "--network", network, "--network-alias", "primary", "-p", "127.0.0.1::5432",
                                "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(replay.docker, "rm", "-f", "-v", primary)

        def query(container, statement, database="app"):
            done = subprocess.run(["docker", "exec", "-i", container, "psql", "-qAt", "-v", "ON_ERROR_STOP=1",
                                   "-U", "pggql", "-d", database], input=statement, capture_output=True, text=True, timeout=60)
            assert done.returncode == 0, (statement, done.stderr)
            return done.stdout.strip()

        def ready(container):
            return subprocess.run(["docker", "exec", container, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]
                                  ).returncode == 0

        replay.wait(lambda: ready(primary), "primary startup")
        primary_port = int(replay.port(primary, 5432))
        replay.docker("exec", primary, "bash", "-c", 'echo "host replication all all scram-sha-256" >> "$PGDATA/pg_hba.conf"')
        query(primary, "SELECT pg_reload_conf()", "pggql")
        query(primary, "CREATE DATABASE app", "pggql")
        for migration in sorted((APP / "migrations").glob("*.sql")):
            query(primary, migration.read_text())
        query(primary, "INSERT INTO seat VALUES (1, 1000000)")
        bind("app", "127.0.0.1", primary_port, "pggql", password)
        standby = replay.docker("run", "-d", "--network", network, "-p", "127.0.0.1::5432", "--user", "postgres",
                                "-e", "PGPASSWORD=" + password, "--entrypoint", "bash", replay.POSTGRES, "-c",
                                "pg_basebackup -h primary -U pggql -D /tmp/data -R -X stream -c fast && "
                                "chmod 700 /tmp/data && exec postgres -D /tmp/data")
        scope.callback(replay.docker, "rm", "-f", "-v", standby)
        replay.wait(lambda: ready(standby), "standby startup")
        standby_port = int(replay.port(standby, 5432))
        # Nothing is acknowledged that the standby does not hold.
        query(primary, "ALTER SYSTEM SET synchronous_standby_names = '*'")
        query(primary, "SELECT pg_reload_conf()")
        replay.wait(lambda: query(primary, "SELECT sync_state FROM pg_stat_replication") == "sync", "synchronous standby")

        relay = Relay(primary_port)
        scope.callback(relay.listener.close)
        metadata = os.path.join(SCRATCH, "failover.json")
        shutil.copy(APP / "project/metadata.json", metadata)
        process, port = serve(binary, log, PG_GQL_DB_HOST="127.0.0.1", PG_GQL_DB_PORT=str(relay.port),
                              PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app", PG_GQL_METADATA_FILE=metadata,
                              PG_GQL_POOL_SIZE="4", PG_GQL_POOL_WAIT_MS="1000", PG_GQL_REQUEST_TIMEOUT_MS="2000",
                              PG_GQL_DB_IDLE_SECONDS="1")
        scope.callback(process.wait, 30)
        scope.callback(process.terminate)
        path, body = "/api/v1/reservations", {"seat_id": 1, "quantity": 1}

        def attempt(key):
            try:
                status, _, answer = rest(port, "POST", path, body, key=key)
            except (OSError, ValueError):
                return None, None
            return status, answer

        acked, failures, stop, broken = {}, [], threading.Event(), []

        def client():
            while not stop.is_set():
                key = str(uuid.uuid4())
                deadline = time.monotonic() + 90
                while True:
                    status, answer = attempt(key)
                    if status == 201:
                        acked[key] = answer["reservation_id"]
                        break
                    failures.append(status)
                    if time.monotonic() > deadline:
                        broken.append((key, status, answer))
                        return
                    time.sleep(0.1)

        clients = [threading.Thread(target=client, daemon=True) for _ in range(4)]
        scope.callback(stop.set)
        for thread in clients:
            thread.start()
        replay.wait(lambda: len(acked) > 40, "load")

        # Partitioned: nothing is acknowledged, and no request hangs.
        replay.docker("pause", primary)
        time.sleep(1)
        during = len(acked)
        time.sleep(5)
        assert len(acked) == during and failures, (during, len(acked))
        query(standby, "SELECT pg_promote()")
        relay.switch(standby_port)
        replay.wait(lambda: len(acked) > during + 40, "writes to the new primary")
        stop.set()
        for thread in clients:
            thread.join(timeout=120)
        assert not broken and not any(thread.is_alive() for thread in clients), broken

        # Each intent once, whether its answer was lost or not.
        rows = set(query(standby, "SELECT reservation_id FROM reservation").split())
        assert rows == {str(value) for value in acked.values()} and len(rows) == len(acked), (len(rows), len(acked))
        assert query(standby, "SELECT available FROM seat") == str(1000000 - len(acked))

        # Idle connections are closed.
        idle = ("SELECT count(*) FROM pg_stat_activity WHERE datname = 'app' AND backend_type = 'client backend' "
                "AND pid <> pg_backend_pid()")
        replay.wait(lambda: query(standby, idle) == "0", "idle connections given back")

        # The old primary is back and writable, and the name points at it again.
        replay.docker("unpause", primary)
        query(primary, "ALTER SYSTEM RESET synchronous_standby_names")
        query(primary, "SELECT pg_reload_conf()")
        time.sleep(1)
        before = query(primary, "SELECT count(*) FROM reservation")
        relay.switch(primary_port)
        for _ in range(3):
            assert attempt(str(uuid.uuid4()))[0] != 201, "written to the old primary"
        assert query(primary, "SELECT count(*) FROM reservation") == before
        relay.switch(standby_port)
        replay.wait(lambda: attempt(str(uuid.uuid4()))[0] == 201, "back on the new primary")
    print(f"failover: {len(acked)} writes, {len(failures)} attempts refused or lost, each once")


def check_receipt_grant(binary):
    """A role that cannot keep receipts does not serve commands."""
    role = f"pggql_bare_{os.getpid()}"
    sql(f"CREATE ROLE {role} LOGIN PASSWORD 'pggql'; GRANT USAGE ON SCHEMA public TO {role};"
        f" GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO {role}")
    try:
        env = {key: value for key, value in os.environ.items() if not key.startswith("PG_GQL_")}
        env.update(PG_GQL_DB_HOST=HOST, PG_GQL_DB_PORT=PORT, PG_GQL_DB_USER=role, PG_GQL_DB_PASSWORD="pggql",
                   PG_GQL_DB_NAME=DATABASE, PG_GQL_ADMIN_SECRET=SECRET,
                   PG_GQL_METADATA_FILE=METADATA, PG_GQL_LISTEN_PORT="0")
        done = subprocess.run([binary], env=env, capture_output=True, text=True, timeout=20)
        assert done.returncode != 0 and "ReceiptsUnavailable" in done.stderr, done.stderr[-2000:]
    finally:
        sql(f"DROP OWNED BY {role}; DROP ROLE {role}")


def main():
    binary, stock, changed = sys.argv[1:4]
    psql("pggql", "-c", f"CREATE DATABASE {DATABASE}")
    try:
        for migration in sorted((APP / "migrations").glob("*.sql")):
            psql(DATABASE, "-f", str(migration))
        bind(DATABASE, HOST, PORT, "pggql", "pggql")
        with open(os.devnull, "w") as log:
            app, port = serve(binary, log, PG_GQL_POOL_SIZE="2")
            single, single_port = serve(binary, log, PG_GQL_POOL_SIZE="1")
            plain, stock_port = serve(stock, log)
            try:
                check(port, stock_port)
                check_rest(port, stock_port)
                check_retries(port, binary)
                check_receipt_grant(binary)
                with socket.socket() as listener:
                    listener.bind(("127.0.0.1", 0))
                    management = listener.getsockname()[1]
                native, native_port = serve(binary, log, PG_GQL_MANAGEMENT_PORT=str(management),
                                            PG_GQL_CORS_ORIGINS="http://app.test")
                try:
                    check_native(native_port, management)
                    check_validators(native_port)
                    check_openapi(native_port, management)
                finally:
                    native.terminate()
                    native.wait(timeout=5)
                check_promotion(binary, stock, changed, log)
                check_replicas(binary, log)
                check_failover(binary, log)
                sql("INSERT INTO seat VALUES (4, 1)")
                assert "errors" not in graphql(single_port, f"mutation {{ {reserve(4)} }}")
            finally:
                for process in (app, single, plain):
                    process.terminate()
                    process.wait(timeout=5)
    finally:
        psql("pggql", "-c", f"DROP DATABASE {DATABASE} WITH (FORCE)")
        shutil.rmtree(SCRATCH)
    print("app-test: ok")


if __name__ == "__main__":
    main()
