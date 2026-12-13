"""G1.09/G1.10: the example application, built from public packages, against a
disposable database. Run by scripts/app-test.sh."""
import json
import os
import socket
import subprocess
import sys
import threading
import time
from pathlib import Path
from urllib.error import URLError
from urllib.request import Request, urlopen

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from bind import bind  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "examples/reservations"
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
               PG_GQL_METADATA_FILE=str(APP / "project/metadata.json"),
               PG_GQL_LISTEN_PORT=str(port), **extra)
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


def rest(port, method, path, body=None, role="member", user=7, content_type="application/json"):
    head = {"x-hasura-admin-secret": SECRET, "x-hasura-role": role, "x-hasura-user-id": str(user)}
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
    assert status == 405 and headers["allow"] == "POST", (status, headers)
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


def main():
    binary, stock = sys.argv[1], sys.argv[2]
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
                sql("INSERT INTO seat VALUES (4, 1)")
                assert "errors" not in graphql(single_port, f"mutation {{ {reserve(4)} }}")
            finally:
                for process in (app, single, plain):
                    process.terminate()
                    process.wait(timeout=5)
    finally:
        psql("pggql", "-c", f"DROP DATABASE {DATABASE} WITH (FORCE)")
    print("app-test: ok")


if __name__ == "__main__":
    main()
