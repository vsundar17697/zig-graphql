"""Connections that are not sending a request must not hold a worker (G3.14):
idle keep-alive clients, half-sent heads and half-sent bodies, with two workers.
Nor must requests that wait for somebody else: a client that sends or reads
slowly, or a service that takes its time. Health checks wait for nobody.

    zig build && python3 test/http/connections_e2e.py
"""
import contextlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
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
from replay import POSTGRES, bind, docker, free_port, http_ok, port, wait  # noqa: E402


def main():
    password, secret = secrets.token_hex(24), secrets.token_hex(32)
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        db = docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + password, POSTGRES)
        scope.callback(docker, "rm", "-f", "-v", db)
        wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0, "PostgreSQL")
        subprocess.run(["docker", "exec", db, "psql", "-q", "-U", "pggql", "-c", "CREATE TABLE item (id int PRIMARY KEY);"
                        "CREATE TABLE page AS SELECT repeat('x', 1000000) AS body FROM generate_series(1, 20)"], check=True)
        database_port = port(db, 5432)
        bind("pggql", "127.0.0.1", database_port, "pggql", password)

        pids = {}

        def cpu_seconds(address):
            """Read from ps where there is no /proc, which counts more coarsely."""
            stat = Path(f"/proc/{pids[address]}/stat")
            if stat.exists():
                fields = stat.read_text().rpartition(")")[2].split()
                return (int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK")
            text = subprocess.check_output(["ps", "-o", "time=", "-p", str(pids[address])], text=True)
            return sum(float(part) * 60 ** power for power, part in enumerate(reversed(text.strip().split(":"))))

        @contextlib.contextmanager
        def serve(**settings):
            listen, management = free_port(), free_port()
            log = Path(directory) / (listen + ".log")
            with log.open("w") as sink:
                process = subprocess.Popen([str(ROOT / "zig-out/bin/pg-gql-server")], stdout=sink, stderr=sink, env={
                    "PG_GQL_DB_PORT": database_port, "PG_GQL_DB_PASSWORD": password, "PG_GQL_ADMIN_SECRET": secret,
                    "PG_GQL_TRACKED_TABLES": "item", "PG_GQL_LISTEN_PORT": listen, "PG_GQL_MANAGEMENT_PORT": management, **settings})
            try:
                wait(lambda: process.poll() is not None or http_ok("http://127.0.0.1:" + listen + "/readyz"), "server")
                assert process.poll() is None, log.read_text()
                pids[int(listen)] = process.pid
                yield int(listen), management
                assert process.poll() is None, log.read_text()
            finally:
                process.terminate()
                process.wait(timeout=20)

        def connect(address, receive=None):
            connection = socket.socket()
            connection.settimeout(20)
            if receive:
                connection.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, receive)
            connection.connect(("127.0.0.1", address))
            return connection

        def request(body=None, close=False, **headers):
            data = json.dumps(body).encode() if body is not None else b""
            lines = ["POST /v1/graphql HTTP/1.1" if body is not None else "GET /healthz HTTP/1.1", "Host: x",
                     "x-hasura-admin-secret: " + secret, *(f"{k.replace('_', '-')}: {v}" for k, v in headers.items())]
            if body is not None:
                lines += ["Content-Type: application/json", f"Content-Length: {len(data)}"]
            if close:
                lines.append("Connection: close")
            return ("\r\n".join(lines) + "\r\n\r\n").encode() + data

        def response(connection):
            """One whole final response's status, head and body."""
            data = b""
            while b"\r\n\r\n" not in data:
                more = connection.recv(65536)
                if not more:
                    return None, data, b""
                data += more
            head, _, body = data.partition(b"\r\n\r\n")
            # One read may hold `100 Continue` and the response it precedes.
            while head.split()[1] == b"100":
                while b"\r\n\r\n" not in body:
                    more = connection.recv(65536)
                    if not more:
                        return None, body, b""
                    body += more
                head, _, body = body.partition(b"\r\n\r\n")
            length = next((int(line.split(b":")[1]) for line in head.lower().split(b"\r\n") if line.startswith(b"content-length:")), 0)
            while len(body) < length:
                more = connection.recv(65536)
                assert more, data
                body += more
            return int(head.split()[1]), head, body

        def metrics(management):
            with urllib.request.urlopen("http://127.0.0.1:" + management + "/metrics", timeout=10) as answer:
                return dict(line.split() for line in answer.read().decode().splitlines() if line and not line.startswith("#"))

        def timed(address, limit=2.0):
            started = time.monotonic()
            with connect(address) as connection:
                connection.sendall(request({"query": "{ item { id } }"}, close=True))
                status, _, body = response(connection)
            took = time.monotonic() - started
            assert status == 200 and json.loads(body) == {"data": {"item": []}}, (status, body)
            assert took < limit, f"a request waited {took:.1f}s behind quiet connections"

        # Refused from the head alone while the body is still being sent: the
        # client gets the status, not a reset, and holds no worker meanwhile.
        with serve(PG_GQL_HTTP_WORKERS="1") as (address, management):
            head = "POST /v1/graphql HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n"
            admin = f"x-hasura-admin-secret: {secret}\r\n"
            for lines, expected in ((head + "Content-Length: 900000\r\n\r\n", 401),
                                    (head + admin + "Content-Length: 900000000\r\n\r\n", 413),
                                    (head + admin + "Content-Length: 5\r\nContent-Length: 6\r\n\r\n", 400)):
                with connect(address) as connection:
                    connection.sendall(lines.encode())
                    for _ in range(8):
                        time.sleep(0.05)
                        connection.sendall(b"x" * 50000)
                    status, answer, _ = response(connection)
                    assert status == expected and b"connection: close" in answer.lower(), (expected, status, answer)
                    assert connection.recv(1) == b"", "more after the answer"
            # One that never stops is cut off, and what it sends is not a request.
            with connect(address) as connection:
                connection.sendall((head + "Content-Length: 900000\r\n\r\n").encode())
                assert response(connection)[0] == 401
                timed(address)
                started = time.monotonic()
                try:
                    while time.monotonic() - started < 10:
                        connection.sendall(request())
                        time.sleep(0.05)
                    raise AssertionError("an ended connection stayed open")
                except OSError:
                    pass
                assert 1 < time.monotonic() - started < 5
            # The request that asks is one.
            wait(lambda: metrics(management)["pg_gql_http_connections_active"] == "1", "every connection closed")

        with serve(PG_GQL_HTTP_WORKERS="2", PG_GQL_HTTP_IDLE_TIMEOUT_SECONDS="8", PG_GQL_HTTP_READ_TIMEOUT_SECONDS="4") as (address, management):
            with contextlib.ExitStack() as clients:
                # Idle after one request each: the common keep-alive client.
                idle = []
                for _ in range(60):
                    connection = clients.enter_context(connect(address))
                    connection.sendall(request())
                    assert response(connection)[0] == 200
                    idle.append(connection)
                # Never a byte, half a head, and a head with most of a body missing.
                quiet = [clients.enter_context(connect(address)) for _ in range(30)]
                heads = [clients.enter_context(connect(address)) for _ in range(30)]
                for connection in heads:
                    connection.sendall(b"POST /v1/graphql HTTP/1.1\r\nHost: x\r\n")
                bodies = [clients.enter_context(connect(address)) for _ in range(30)]
                for connection in bodies:
                    connection.sendall(request({"query": "{ item { id } }"})[:-10])
                time.sleep(0.5)
                for _ in range(10):
                    timed(address)
                assert int(metrics(management)["pg_gql_http_connections_active"]) >= 150

                # A client of HTTP/1.0 is told of the end, where it asked to stay
                # too: it would wait for one that comes only when it is idle.
                with connect(address) as old:
                    old.sendall(request().replace(b"HTTP/1.1", b"HTTP/1.0").replace(b"\r\n\r\n", b"\r\nConnection: Keep-Alive\r\n\r\n"))
                    status, head, _ = response(old)
                    assert status == 200 and b"connection: close" in head.lower(), head
                    old.settimeout(4)
                    assert old.recv(1) == b"", "more after the answer"

                # A parked connection is still served, and may pipeline.
                idle[0].sendall(request() + request())
                assert response(idle[0])[0] == 200
                # A request that arrives in pieces within the deadline is whole.
                whole = request({"query": "{ item { id } }"})
                with connect(address) as slow:
                    for part in (whole[:20], whole[20:-5], whole[-5:]):
                        slow.sendall(part)
                        time.sleep(0.3)
                    assert response(slow)[0] == 200
                # Many clients send the head and the body apart. The rest is
                # noticed when it comes, not at the next look some 20 ms on.
                head, _, body = whole.partition(b"\r\n\r\n")
                with connect(address) as split:
                    split.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                    took = []
                    for part in range(24):
                        first, rest = (head + b"\r\n\r\n", body) if part % 2 else (whole[:20], whole[20:])
                        split.sendall(first)
                        time.sleep(0.003)
                        began = time.perf_counter()
                        split.sendall(rest)
                        assert response(split)[0] == 200
                        took.append((time.perf_counter() - began) * 1000)
                    assert sorted(took)[12] < 8, took
                # An answer larger than one write is not held until the client
                # acknowledges its first part, which it may put off for 40 ms.
                every = "types { name description fields { name type { name kind ofType { name kind } } } }"
                large = request({"query": "{ a: __schema { %s } b: __schema { %s } }" % (every, every)})
                with connect(address) as client:
                    took = []
                    for _ in range(25):
                        began = time.perf_counter()
                        client.sendall(large)
                        status, _, body = response(client)
                        took.append((time.perf_counter() - began) * 1000)
                        assert status == 200 and len(body) > 17000, (status, len(body))
                    assert sorted(took)[12] < 30, took
                # One byte at a time is still one request, and one that closes
                # its side halfway costs no more than any other.
                with connect(address) as dribble, connect(address) as gone:
                    dribble.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                    gone.sendall(whole[:-5])
                    gone.shutdown(socket.SHUT_WR)
                    before = cpu_seconds(address)
                    for byte in whole:
                        dribble.sendall(bytes([byte]))
                        time.sleep(0.002)
                    assert response(dribble)[0] == 200
                    assert cpu_seconds(address) - before < 0.3, cpu_seconds(address) - before
                # A client that waits for 100 before its body is not kept waiting.
                with connect(address) as polite:
                    head, _, body = whole.partition(b"\r\n\r\n")
                    polite.sendall(head + b"\r\nExpect: 100-continue\r\n\r\n")
                    polite.settimeout(2)
                    assert polite.recv(100).startswith(b"HTTP/1.1 100"), "no 100 Continue"
                    polite.sendall(body)
                    assert response(polite)[0] == 200
                # Nor is one that sends both at once, as most do, and an
                # expectation nobody can meet is refused and not fatal.
                for value, status in (("100-continue", 200), ("something-else", 400)):
                    with connect(address) as eager:
                        head, _, body = whole.partition(b"\r\n\r\n")
                        eager.sendall(head + b"\r\nExpect: " + value.encode() + b"\r\n\r\n" + body)
                        # Long enough for both to arrive together.
                        time.sleep(0.2)
                        found = response(eager)[0]
                        assert found == status, (value, found)
                # The operator's listener reads bodies too.
                with connect(int(management)) as operator:
                    payload = b'{"expected":"x","metadata":{}}'
                    operator.sendall(b"POST /revision HTTP/1.1\r\nHost: x\r\nx-hasura-admin-secret: " + secret.encode() +
                                     b"\r\nContent-Type: application/json\r\nExpect: 100-continue\r\nContent-Length: %d\r\n\r\n" % len(payload) + payload)
                    assert operator.recv(100).startswith(b"HTTP/1.1 "), "the operator was not answered"
                timed(address)

                # A head the parser refuses is answered at once, not after a
                # wait for a body framed by a guess, and is counted.
                for malformed, status in ((b"POST /v1/graphql HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\nContent-Length: 30\r\n\r\n{}", 400),
                                          (b"POST /v1/graphql HTTP/1.1\r\nHost: x\r\nContent-Length: two\r\n\r\n", 400),
                                          # Each hides a body's framing: read leniently, the body is a second request.
                                          (b"GET /healthz HTTP/1.1\r\nHost: x\r\nContent-Length : 35\r\n\r\nGET /healthz HTTP/1.1\r\nHost: x\r\n\r\n", 400),
                                          (b"GET /healthz HTTP/1.1\r\nHost: x\r\nContent-Length 35\r\n\r\nGET /healthz HTTP/1.1\r\nHost: x\r\n\r\n", 400),
                                          (b"GET /healthz HTTP/1.1\r\nHost: x\r\nTransfer-Encoding : chunked\r\n\r\n0\r\n\r\n", 400),
                                          (b"GET /healthz HTTP/1.1\r\nHost: x\r\nX: a\nContent-Length: 35\r\n\r\nGET /healthz HTTP/1.1\r\nHost: x\r\n\r\n", 400),
                                          (b"GET /healthz HTTP/1.1\r\nHost: x\r\nX: " + b"a" * 20000 + b"\r\n\r\n", 431)):
                    started = time.monotonic()
                    with connect(address) as connection:
                        connection.sendall(malformed)
                        found, head, _ = response(connection)
                    assert found == status and b"connection: close" in head.lower(), (found, head)
                    assert time.monotonic() - started < 1, "a malformed head waited for the read deadline"
                assert int(metrics(management)["pg_gql_http_malformed_requests_total"]) == 7
                timed(address)

                # The read deadline: a stalled body is told, a stalled head is closed.
                for connection in bodies:
                    assert response(connection)[0] == 408
                for connection in heads:
                    assert response(connection)[0] is None
                assert int(metrics(management)["pg_gql_http_read_timeouts_total"]) >= 60
                # And the idle deadline ends the rest.
                for connection in quiet + idle[1:]:
                    assert connection.recv(1) == b""
                wait(lambda: int(metrics(management)["pg_gql_http_connections_active"]) <= 1, "connections to close")
                timed(address)

        # Held connections are bounded: workers plus the queue. One more takes the
        # place of the one that has been idle longest, and is refused only once
        # none is idle.
        with serve(PG_GQL_HTTP_WORKERS="1", PG_GQL_HTTP_QUEUE_CAPACITY="3", PG_GQL_HTTP_IDLE_TIMEOUT_SECONDS="30") as (address, management):
            with contextlib.ExitStack() as clients:
                # `/readyz` polls during startup are closed by now.
                time.sleep(0.5)
                held = []
                for _ in range(4):
                    held.append(clients.enter_context(connect(address)))
                    time.sleep(0.02)
                for first in range(2):
                    held.append(clients.enter_context(connect(address)))
                    assert held[first].recv(1) == b"", "no room was made"
                    held[-1].sendall(request())
                    assert response(held[-1])[0] == 200
                found = metrics(management)
                assert (found["pg_gql_http_connections_active"], found["pg_gql_http_connections_rejected_total"]) == ("5", "0"), found
                # One that has only just been answered is not idle yet.
                time.sleep(0.3)
                half, whole = [], request({"query": "{ item { id } }"})
                for _ in range(4 + 32):
                    half.append(clients.enter_context(connect(address)))
                    half[-1].sendall(whole[:40])
                    time.sleep(0.005)
                with connect(address) as over:
                    try:
                        assert over.recv(1) == b"", "over the limit, and kept"
                    except ConnectionResetError:
                        pass
                assert int(metrics(management)["pg_gql_http_connections_rejected_total"]) == 1
                for connection in half:
                    connection.sendall(whole[40:])
                    assert response(connection)[0] == 200

        # A service that takes its time, and clients that send or read slowly.
        go = threading.Event()

        class Late(BaseHTTPRequestHandler):
            def do_POST(self):
                self.rfile.read(int(self.headers["Content-Length"]))
                go.wait(20)
                body = b'{"text":"late"}'
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *args):
                pass

        service = ThreadingHTTPServer(("127.0.0.1", 0), Late)
        service.daemon_threads = True
        scope.callback(service.server_close)
        scope.callback(service.shutdown)
        threading.Thread(target=service.serve_forever, daemon=True).start()
        declared = Path(directory) / "metadata.json"
        declared.write_text(json.dumps({
            "version": 1, "tables": ["item", "page"],
            "action_types": [{"name": "Said", "kind": "object", "fields": [{"name": "text", "type": "String!"}]}],
            "actions": [{"name": "late", "operation": "query", "output": "Said", "url": f"http://127.0.0.1:{service.server_address[1]}/"}]}))
        settings = {"PG_GQL_TRACKED_TABLES": "", "PG_GQL_METADATA_FILE": str(declared), "PG_GQL_HTTP_WORKERS": "2"}

        def healthy(address, limit=0.5):
            for path in ("/healthz", "/readyz"):
                started = time.monotonic()
                assert http_ok(f"http://127.0.0.1:{address}{path}"), path
                assert time.monotonic() - started < limit, f"{path} took {time.monotonic() - started:.1f}s"

        with serve(**settings, PG_GQL_MAX_RESULT_BYTES="33554432") as (address, management), contextlib.ExitStack() as clients:
            whole = request({"query": "{ item { id } }"})
            asking = [clients.enter_context(connect(address)) for _ in range(12)]
            for connection in asking:
                connection.sendall(request({"query": "{ late { text } }"}))
            head, _, body = whole.partition(b"\r\n\r\n")
            padded = body[:-1] + b" " * 60000 + b"}"
            head = head.replace(b"Content-Length: %d" % len(body), b"Content-Length: %d" % len(padded))
            sending = [clients.enter_context(connect(address)) for _ in range(12)]
            for connection in sending:
                connection.sendall(head + b"\r\n\r\n" + padded[:30000])
            large = request({"query": "{ page(limit: 3) { body } }"})
            reading = [clients.enter_context(connect(address, 4096)) for _ in range(12)]
            for connection in reading:
                connection.sendall(large)
            time.sleep(1)
            for _ in range(5):
                timed(address, 0.5)
            healthy(address)
            # All of them are served in the end, and none has lost a byte.
            go.set()
            for connection in asking:
                status, _, body = response(connection)
                assert (status, json.loads(body)) == (200, {"data": {"late": {"text": "late"}}}), (status, body)
            for connection in sending:
                connection.sendall(padded[30000:])
                status, _, body = response(connection)
                assert (status, json.loads(body)) == (200, {"data": {"item": []}}), (status, body)
            for connection in reading:
                status, _, body = response(connection)
                assert status == 200 and json.loads(body) == {"data": {"page": [{"body": "x" * 1000000}] * 3}}, (status, len(body))
                connection.sendall(whole)
                assert response(connection)[0] == 200
            assert metrics(management)["pg_gql_http_write_timeouts_total"] == "0"
        # A stop leaves clients the time to read what they were answered.
        with contextlib.ExitStack() as clients:
            read = []

            def late(connection):
                time.sleep(1)
                read.append(b"".join(iter(lambda: connection.recv(1 << 20), b"")))

            with serve(**settings) as (address, _):
                reading = [clients.enter_context(connect(address, 4096)) for _ in range(3)]
                for connection in reading:
                    connection.sendall(large)
                    assert connection.recv(12) == b"HTTP/1.1 200"
                readers = [threading.Thread(target=late, args=(connection,)) for connection in reading]
                for reader in readers:
                    reader.start()
            for reader in readers:
                reader.join()
            for text in read:
                assert json.loads(text.partition(b"\r\n\r\n")[2]) == {"data": {"page": [{"body": "x" * 1000000}] * 3}}, len(text)

        # What clients have yet to read is bounded too. Past that, the one that
        # has read nothing for longest is let go, and the rest are not.
        with serve(**settings, PG_GQL_MAX_RESULT_BYTES="4000000") as (address, management), contextlib.ExitStack() as clients:
            reading = []
            for _ in range(8):
                reading.append(clients.enter_context(connect(address, 4096)))
                reading[-1].sendall(request({"query": "{ page(limit: 3) { body } }"}))
                time.sleep(0.1)
            timed(address, 0.5)
            lost = int(metrics(management)["pg_gql_http_write_timeouts_total"])
            assert 1 <= lost <= 6, lost
            status, _, body = response(reading[-1])
            assert status == 200 and len(json.loads(body)["data"]["page"]) == 3

        # Queries that wait on a locked table keep their places, for each has a
        # database connection. The server is not taken for dead meanwhile.
        with serve(**settings, PG_GQL_POOL_SIZE="4") as (address, _), contextlib.ExitStack() as clients:
            subprocess.Popen(["docker", "exec", db, "psql", "-q", "-U", "pggql", "-c",
                              "BEGIN; LOCK TABLE item; SELECT pg_sleep(4); COMMIT"], stdout=subprocess.DEVNULL)
            time.sleep(1)
            waiting = [clients.enter_context(connect(address)) for _ in range(8)]
            for connection in waiting:
                connection.sendall(request({"query": "{ item { id } }"}))
            time.sleep(0.5)
            for _ in range(4):
                healthy(address)
            for connection in waiting:
                assert response(connection)[0] == 200

        # A stop ends idle connections at once.
        started = time.monotonic()
        with serve(PG_GQL_HTTP_IDLE_TIMEOUT_SECONDS="30") as (address, _):
            lingering = connect(address)
            lingering.sendall(request())
            assert response(lingering)[0] == 200
            started = time.monotonic()
        assert time.monotonic() - started < 10 and lingering.recv(1) == b""
        lingering.close()
        # A client that stops reading a large answer keeps no database connection.
        with serve(PG_GQL_TRACKED_TABLES="item,page", PG_GQL_POOL_SIZE="1", PG_GQL_POOL_WAIT_MS="2000",
                   PG_GQL_MAX_RESULT_BYTES="33554432") as (listen, _):
            with connect(listen) as slow, connect(listen) as other:
                slow.sendall(request({"query": "{ page { body } }"}))
                assert slow.recv(12) == b"HTTP/1.1 200"
                other.sendall(request({"query": "{ item { id } }"}))
                status, _, body = response(other)
                assert status == 200 and json.loads(body) == {"data": {"item": []}}, (status, body)
    print("connections e2e passed")


if __name__ == "__main__":
    main()
