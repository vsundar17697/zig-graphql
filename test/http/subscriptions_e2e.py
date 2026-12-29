"""GraphQL over WebSocket, and the subscriptions held on it: the protocol, who
sees which rows and for how long, what a reader shares, and clients that lag,
leave or lie.

    zig build && python3 test/http/subscriptions_e2e.py
"""
import base64
import contextlib
import http.server
import json
import os
from pathlib import Path
import re
import secrets
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
sys.path.insert(0, str(ROOT / "test/http"))
from auth_e2e import AUDIENCE, ISSUER, Shared, request  # noqa: E402
from replay import POSTGRES, bind, docker, free_port, http_ok, port, wait  # noqa: E402

SEED = """
CREATE TABLE item (id int PRIMARY KEY, owner text NOT NULL, label text NOT NULL DEFAULT '');
INSERT INTO item VALUES (1, 'u1', 'a'), (2, 'u2', 'b'), (3, 'u1', 'c');
CREATE TABLE notice (id int PRIMARY KEY, body text NOT NULL);
INSERT INTO notice VALUES (1, 'hello');
CREATE TABLE large (id int PRIMARY KEY, body text NOT NULL);
INSERT INTO large SELECT i, repeat('x', 1000000) FROM generate_series(1, 4) i;
CREATE TYPE mood AS ENUM ('calm', 'loud');
CREATE TABLE mixed (id int PRIMARY KEY, owner text NOT NULL, code char(3), mood mood, amount numeric, at timestamptz, facts jsonb);
INSERT INTO mixed SELECT i, 'm' || i, 'abc', 'loud', i + 0.5, '2026-01-01', '{"k": [1]}' FROM generate_series(1, 40) i;
"""
OWN = {"owner": {"_eq": {"session": "x-hasura-user-id"}}}


def metadata(notice={}, roles=("user", "quiet", "app")):
    declared = [
        {"name": "user", "select": [
            {"collection": "item", "columns": ["id", "label"], "predicate": OWN, "allow_aggregates": True},
            {"collection": "large", "columns": ["id", "body"], "predicate": {}}]},
        {"name": "quiet", "select": [
            {"collection": "notice", "columns": ["id", "body"], "predicate": {}, "subscription_root_fields": ["select_by_pk"]}]},
        {"name": "app", "select": [
            {"collection": "notice", "columns": ["id", "body"], "predicate": notice, "query_root_fields": []}]},
    ]
    return {"version": 1, "tables": ["item", "notice", "large"], "roles": [role for role in declared if role["name"] in roles]}


class Closed(Exception):
    pass


class Client:
    """As little of a WebSocket client as the protocol needs."""

    def __init__(self, address, headers={}, protocol="graphql-transport-ws", receive=None):
        self.socket = socket.socket()
        if receive:
            self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, receive)
        self.socket.settimeout(10)
        self.socket.connect(("127.0.0.1", address))
        lines = {"Host": f"127.0.0.1:{address}", "Connection": "Upgrade", "Upgrade": "websocket", "Sec-WebSocket-Version": "13",
                 "Sec-WebSocket-Key": base64.b64encode(os.urandom(16)).decode(), "Sec-WebSocket-Protocol": protocol, **headers}
        self.socket.sendall(("GET /v1/graphql HTTP/1.1\r\n" + "".join(f"{k}: {v}\r\n" for k, v in lines.items() if v is not None) + "\r\n").encode())
        self.buffer = b""
        while b"\r\n\r\n" not in self.buffer:
            data = self.socket.recv(4096)
            if not data:
                break
            self.buffer += data
        head, _, self.buffer = self.buffer.partition(b"\r\n\r\n")
        self.head = head.decode()
        self.status = int(self.head.split()[1])

    def fileno(self):
        return self.socket.fileno()

    def frame(self, opcode, data, last=True):
        mask = os.urandom(4)
        size = len(data)
        length = bytes([0x80 | size]) if size < 126 else b"\xfe" + struct.pack(">H", size) if size < 65536 else b"\xff" + struct.pack(">Q", size)
        return bytes([opcode | (0x80 if last else 0)]) + length + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data))

    def send(self, message):
        self.socket.sendall(self.frame(1, json.dumps(message).encode()))

    def take(self, size):
        while len(self.buffer) < size:
            data = self.socket.recv(1 << 16)
            if not data:
                raise Closed(None)
            self.buffer += data
        found, self.buffer = self.buffer[:size], self.buffer[size:]
        return found

    def raw(self, timeout=10):
        self.socket.settimeout(timeout)
        first, second = self.take(2)
        assert first & 0x80 and not second & 0x80, "whole and unmasked"
        size = second
        if size == 126:
            size, = struct.unpack(">H", self.take(2))
        elif size == 127:
            size, = struct.unpack(">Q", self.take(8))
        return first & 15, self.take(size)

    def read(self, timeout=10):
        while True:
            opcode, data = self.raw(timeout)
            if opcode == 8:
                raise Closed(struct.unpack(">H", data[:2])[0])
            if opcode == 1:
                return json.loads(data)

    def silent(self, seconds):
        try:
            found = self.read(seconds)
        except TimeoutError:
            return
        raise AssertionError(f"sent {found}")

    def closes(self, code, timeout=10):
        try:
            found = self.read(timeout)
        except Closed as closed:
            assert closed.args[0] == code, (closed.args[0], code)
            return self.socket.close()
        raise AssertionError(f"sent {found}")

    def subscribe(self, name, query, **payload):
        self.send({"id": name, "type": "subscribe", "payload": {"query": query, **payload}})

    def next(self, name, timeout=10):
        found = self.read(timeout)
        assert found["type"] == "next" and found["id"] == name, found
        return found["payload"]


def client(address, headers={}, **options):
    """Connected, and known by the headers of its first message."""
    opened = Client(address, **options)
    assert opened.status == 101 and "sec-websocket-protocol: graphql-transport-ws" in opened.head.lower(), opened.head
    opened.send({"type": "connection_init", "payload": {"headers": headers}})
    found = opened.read()
    assert found == {"type": "connection_ack"}, found
    return opened


def main():
    password, secret, key = secrets.token_hex(24), secrets.token_hex(32), secrets.token_hex(32)
    admin = {"X-Hasura-Admin-Secret": secret}
    signer = Shared("shared", key)

    def bearer(user="u1", role="user", **changed):
        claims = {"x-hasura-default-role": role, "x-hasura-allowed-roles": [role], "x-hasura-user-id": user}
        return {"Authorization": "Bearer " + signer.token(sub=user, **{"https://hasura.io/jwt/claims": claims, **changed})}

    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        db = docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + password, POSTGRES)
        scope.callback(docker, "rm", "-f", "-v", db)
        wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0, "PostgreSQL")

        def sql(text):
            return subprocess.run(["docker", "exec", "-i", db, "psql", "-qAt", "-v", "ON_ERROR_STOP=1", "-U", "pggql"],
                                  input=text, text=True, capture_output=True, check=True).stdout.strip()

        sql(SEED)
        database_port = port(db, 5432)
        bind("pggql", "127.0.0.1", database_port, "pggql", password)

        @contextlib.contextmanager
        def serve(declared=metadata(), **settings):
            listen, management = free_port(), free_port()
            name = Path(directory) / listen
            Path(f"{name}.json").write_text(json.dumps(declared))
            log = Path(f"{name}.log")
            with log.open("w") as sink:
                environment = {
                    "PG_GQL_DB_PORT": database_port, "PG_GQL_DB_PASSWORD": password, "PG_GQL_ADMIN_SECRET": secret,
                    "PG_GQL_METADATA_FILE": f"{name}.json", "PG_GQL_LISTEN_PORT": listen, "PG_GQL_MANAGEMENT_PORT": management,
                    "PG_GQL_JWT_HS256_KEY": key, "PG_GQL_JWT_ISSUER": ISSUER, "PG_GQL_JWT_AUDIENCE": AUDIENCE,
                    "PG_GQL_SUBSCRIPTION_INTERVAL_MS": "100", **settings}
                process = subprocess.Popen([str(ROOT / "zig-out/bin/pg-gql-server")], stdout=sink, stderr=sink,
                                           env={name: value for name, value in environment.items() if value is not None})

            def metric(wanted):
                with urllib.request.urlopen(f"http://127.0.0.1:{management}/metrics") as response:
                    return int(re.search(rf"^pg_gql_{wanted} (\d+)$", response.read().decode(), re.M)[1])

            metric.management, metric.process, metric.log = int(management), process, log
            try:
                wait(lambda: process.poll() is not None or http_ok("http://127.0.0.1:" + listen + "/readyz"), "server")
                assert process.poll() is None, log.read_text()
                yield int(listen), metric
                assert process.poll() is None, log.read_text()
            finally:
                process.terminate()
                code = process.wait(timeout=20)
            text = log.read_text()
            assert code == 0 and "panic" not in text and "leaked" not in text, (code, text[-4000:])

        with serve() as (address, metric):
            # The protocol: what opens a connection, and what ends one.
            assert Client(address, protocol="graphql-ws").status == 400
            assert Client(address, {"Sec-WebSocket-Version": "8"}).status == 400
            assert Client(address, {"Sec-WebSocket-Key": None}).status == 400
            assert Client(address, {"Origin": "https://elsewhere.test"}).status == 403
            assert request(f"http://127.0.0.1:{address}/v1/graphql", admin, {"query": "subscription { item { id } }"})[1]["errors"]

            early = Client(address)
            early.subscribe("a", "subscription { item { id } }")
            early.closes(4401)
            for headers in ({}, {"X-Hasura-Admin-Secret": "wrong"}, {**admin, "X-Hasura-Role": "absent"}, {"Authorization": "Bearer x"},
                            bearer(exp=int(time.time()) - 1), {**bearer(), "X-Hasura-Role": "quiet"}):
                refused = Client(address)
                refused.send({"type": "connection_init", "payload": {"headers": headers}})
                refused.closes(4403)
            for sent in ("no", "[]", '{"type":1}', '{"type":"start"}', '{"type":"connection_init","payload":[]}',
                         json.dumps({"type": "connection_init", "payload": {"headers": {"a": "b\r\nX-Hasura-Role: admin"}}})):
                refused = Client(address)
                refused.socket.sendall(refused.frame(1, sent.encode()))
                refused.closes(4400)
            again = client(address, admin)
            again.send({"type": "connection_init"})
            again.closes(4429)
            for bad, code in ((bytes([0x81, 0x01, 0x20]), 1002), (bytes([0xF1, 0x80, 0, 0, 0, 0]), 1002),
                              (bytes([0x81, 0xFF]) + struct.pack(">Q", 1 << 40), 1009), (again.frame(0, b"x"), 1002), (again.frame(2, b"{}"), 4400)):
                broken = client(address, admin)
                broken.socket.sendall(bad)
                broken.closes(code)

            # In parts, beside pings, and byte by byte.
            slow = client(address, admin)
            text = json.dumps({"id": "q", "type": "subscribe", "payload": {"query": "{ notice { id } }"}}).encode()
            for byte in slow.frame(1, text[:20], False) + slow.frame(9, b"hi") + slow.frame(0, text[20:]):
                slow.socket.sendall(bytes([byte]))
            assert slow.raw() == (10, b"hi")
            assert slow.next("q") == {"data": {"notice": [{"id": 1}]}}
            assert slow.read() == {"type": "complete", "id": "q"}
            slow.send({"type": "ping"})
            assert slow.read() == {"type": "pong"}
            slow.subscribe("m", 'mutation { insert_notice_one(object: {id: 9, body: "x"}) { id } }')
            assert slow.next("m") == {"data": {"insert_notice_one": {"id": 9}}}
            assert slow.read()["type"] == "complete"
            sql("DELETE FROM notice WHERE id = 9")
            for query in ("subscription { absent }", "subscription { item { id } notice { id } }", "subscription { __typename }", "nonsense",
                          "subscription { insert_item { affected_rows } }"):
                slow.subscribe("bad", query)
                found = slow.read()
                assert found["type"] == "error" and found["id"] == "bad" and found["payload"][0]["message"], found
            slow.subscribe("one", "subscription { notice { id } }")
            slow.next("one")
            slow.subscribe("one", "subscription { notice { id } }")
            slow.closes(4409)
            wait(lambda: metric("websockets_active") == 0 and metric("subscriptions_active") == 0 and metric("subscription_queries_active") == 0, "sockets to be let go")

            # Changes arrive, and nothing else does.
            first, second = client(address, bearer("u1")), client(address, bearer("u2"))
            query = "subscription Mine($n: Int!) { mine: item(where: {id: {_gt: $n}}, order_by: {id: asc}) { id label } }"
            for held, own in ((first, [{"id": 1, "label": "a"}, {"id": 3, "label": "c"}]), (second, [{"id": 2, "label": "b"}])):
                held.subscribe("s", query, variables={"n": 0}, operationName="Mine")
                assert held.next("s") == {"data": {"mine": own}}
            first.silent(0.5)
            sql("UPDATE item SET label = 'z' WHERE id = 3")
            started = time.monotonic()
            assert first.next("s")["data"]["mine"][1] == {"id": 3, "label": "z"}
            assert time.monotonic() - started < 2
            second.silent(0.4)
            first.subscribe("count", "subscription { item_aggregate { aggregate { count } } }")
            assert first.next("count") == {"data": {"item_aggregate": {"aggregate": {"count": 2}}}}
            first.subscribe("row", "subscription { item_by_pk(id: 3) { label } }")
            assert first.next("row") == {"data": {"item_by_pk": {"label": "z"}}}
            first.send({"id": "s", "type": "complete"})
            sql("DELETE FROM item WHERE id = 3")
            found = {message["id"]: message["payload"]["data"] for message in (first.read(), first.read())}
            assert found == {"count": {"item_aggregate": {"aggregate": {"count": 1}}}, "row": {"item_by_pk": None}}, found
            first.silent(0.4)
            sql("INSERT INTO item VALUES (3, 'u1', 'c')")
            first.socket.close()
            second.socket.close()

            # A role may be offered fewer subscriptions than queries, or more.
            quiet, app = client(address, bearer(role="quiet")), client(address, bearer(role="app"))
            quiet.subscribe("s", "subscription { notice { id } }")
            assert quiet.read()["type"] == "error"
            quiet.subscribe("s", "subscription { notice_by_pk(id: 1) { body } }")
            assert quiet.next("s") == {"data": {"notice_by_pk": {"body": "hello"}}}
            app.subscribe("q", "{ notice { id } }")
            assert app.read()["type"] == "error"
            app.subscribe("s", "subscription { notice { id } }")
            assert app.next("s") == {"data": {"notice": [{"id": 1}]}}
            quiet.subscribe("schema", "{ __schema { subscriptionType { name fields { name } } } }")
            assert quiet.next("schema")["data"]["__schema"]["subscriptionType"] == {"name": "subscription_root", "fields": [{"name": "notice_by_pk"}]}
            quiet.socket.close()
            app.socket.close()
            wait(lambda: metric("subscriptions_active") == 0, "subscriptions to end")

            # Callers whose rules read the same share one read; others do not.
            crowd = [client(address, bearer(f"u{n % 2 + 1}", "app" if n % 3 else "user")) for n in range(30)]
            for n, held in enumerate(crowd):
                held.subscribe("s", "subscription { notice { body } }" if n % 3 else "subscription { item { id } }")
                held.next("s")
            assert metric("subscriptions_active") == 30 and metric("subscription_queries_active") == 3
            before = metric("subscription_reads_total")
            time.sleep(1)
            assert metric("subscription_reads_total") - before <= 33
            sql("UPDATE notice SET body = 'news'")
            for n, held in enumerate(crowd):
                if n % 3:
                    assert held.next("s") == {"data": {"notice": [{"body": "news"}]}}
                else:
                    held.silent(0.05)
            sql("UPDATE notice SET body = 'hello'")
            for held in crowd:
                held.socket.close()
            wait(lambda: metric("subscription_queries_active") == 0, "reads to end")

            # What identified the caller ends, and so does what is sent.
            ending = client(address, bearer(exp=int(time.time()) + 3))
            ending.subscribe("s", "subscription { item { id } }")
            ending.next("s")
            ending.closes(4403, 8)

            # A connection holds only so many.
            full = client(address, admin)
            for n in range(101):
                full.subscribe(str(n), "subscription { notice { id } }")
            answers = [full.read() for _ in range(101)]
            assert [answer["type"] for answer in answers] == ["next"] * 100 + ["error"], answers[-1]
            full.socket.close()

            # A client that takes nothing holds up nobody, and is let go.
            lagging, prompt = client(address, bearer(), receive=4096), client(address, bearer())
            for held in (lagging, prompt):
                held.subscribe("s", "subscription { large(order_by: {id: asc}) { id body } }")
            assert len(prompt.next("s")["data"]["large"]) == 4
            for n in range(1, 6):
                sql(f"UPDATE large SET body = repeat('{n}', 1000000)")
                assert prompt.next("s")["data"]["large"][3]["body"][0] == str(n)
            # Once it reads again it is told only of the newest.
            assert lagging.next("s")["data"]["large"][0]["body"][0] == "x"
            assert lagging.next("s")["data"]["large"][0]["body"][0] == "5"
            prompt.silent(0.3)
            lagging.socket.close()
            prompt.socket.close()

        # One that takes nothing and goes on asking holds up nobody either.
        with serve(PG_GQL_HTTP_WORKERS="1") as (address, metric):
            lagging = client(address, bearer(), receive=4096)
            for name in "ab":
                lagging.subscribe(name, "subscription { large { body } }")
            time.sleep(0.5)
            began = time.monotonic()
            assert request(f"http://127.0.0.1:{address}/v1/graphql", bearer(), {"query": "{ item { id } }"})[0] == 200
            assert time.monotonic() - began < 0.5, time.monotonic() - began
            assert [len(lagging.next(name)["data"]["large"]) for name in "ab"] == [4, 4]
            lagging.socket.close()

        # A write timeout ends one that never reads, without a worker.
        with serve(PG_GQL_HTTP_WRITE_TIMEOUT_SECONDS="1", PG_GQL_HTTP_WORKERS="1") as (address, metric):
            lagging = client(address, bearer(), receive=4096)
            lagging.subscribe("s", "subscription { large { body } }")
            wait(lambda: metric("subscriptions_active") == 1, "the subscription")
            idle = [client(address, bearer()) for _ in range(20)]
            wait(lambda: metric("subscriptions_active") == 0 and metric("http_write_timeouts_total") == 1, "the slow client to go")
            assert request(f"http://127.0.0.1:{address}/v1/graphql", bearer(), {"query": "{ item { id } }"})[0] == 200
            # The database goes and comes back under a subscription.
            held = idle[0]
            held.subscribe("s", "subscription { item { id } }")
            assert held.next("s") == {"data": {"item": [{"id": 1}, {"id": 3}]}}
            docker("pause", db)
            docker("unpause", db)
            sql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE pid <> pg_backend_pid() AND datname = 'pggql'")
            sql("DELETE FROM item WHERE id = 3")
            deadline = time.monotonic() + 20
            while (found := held.next("s")) != {"data": {"item": [{"id": 1}]}}:
                assert "errors" in found and time.monotonic() < deadline, found
            sql("INSERT INTO item VALUES (3, 'u1', 'c')")
            held.next("s")
            # Stopping says so to those still there, and to one being answered just then.
            holding = subprocess.Popen(["docker", "exec", db, "psql", "-qAt", "-U", "pggql", "-c", "BEGIN; LOCK large; SELECT pg_sleep(3); COMMIT"], stdout=subprocess.DEVNULL)
            locks = "SELECT count(*) FROM pg_locks WHERE relation = 'large'::regclass AND "
            wait(lambda: sql(locks + "granted AND mode = 'AccessExclusiveLock'") == "1", "the lock")
            idle[1].subscribe("s", "subscription { large { id } }")
            wait(lambda: sql(locks + "NOT granted") == "1", "the read to wait for it")
            metric.process.terminate()
            assert len(idle[1].next("s")["data"]["large"]) == 4
            holding.wait()
            for held in idle:
                held.closes(1001)
            metric.process.wait(timeout=20)
            metric.process.poll = lambda: None

        # Reads that differ only in what they are given are asked about together,
        # whatever that is, and each answer still goes to its own caller only.
        declared = {**metadata(), "tables": ["item", "notice", "large", "mixed"]}
        declared["roles"] = [*declared["roles"], {"name": "mix", "select": [
            {"collection": "mixed", "columns": ["id", "code", "mood", "amount", "at", "facts"],
             "predicate": OWN}]}]
        shapes = {
            "$v: Int!": ("id: {_eq: $v}", lambda n: n),
            "$v: [Int!]!": ("id: {_in: $v}", lambda n: [n, 99, n + 1000]),
            "$v: bpchar!": ("code: {_eq: $v}", lambda n: "abc"),
            "$v: mood!": ("mood: {_neq: $v}", lambda n: "calm"),
            "$v: numeric!": ("amount: {_eq: $v}", lambda n: n + 0.5),
            "$v: timestamptz!": ("at: {_lt: $v}", lambda n: f"2026-02-{n % 28 + 1:02}"),
            "$v: jsonb!": ("facts: {_contains: $v}", lambda n: {"k": [1]}),
        }
        with serve(declared) as (address, metric):
            for given, (where, value) in shapes.items():
                held = [client(address, bearer(f"m{n}", "mix")) for n in range(1, 41)]
                for n, one in enumerate(held, 1):
                    one.subscribe("s", "subscription (%s) { mixed(where: {%s}) { id amount } }" % (given, where), variables={"v": value(n)})
                    found = one.next("s")
                    assert found == {"data": {"mixed": [{"id": n, "amount": str(n + 0.5)}]}}, (given, n, found)
                assert metric("subscription_queries_active") == 40
                time.sleep(1.5)
                before = metric("subscription_reads_total")
                time.sleep(1)
                # 400 by themselves.
                assert metric("subscription_reads_total") - before < 80, (given, metric("subscription_reads_total") - before)
                sql("UPDATE mixed SET code = 'abc', facts = facts || '{\"n\": 1}', owner = 'nobody' WHERE id = 7")
                assert held[6].next("s") == {"data": {"mixed": []}}
                sql("UPDATE mixed SET owner = 'm7' WHERE id = 7")
                assert held[6].next("s") == {"data": {"mixed": [{"id": 7, "amount": "7.5"}]}}
                for n, one in enumerate(held, 1):
                    if n % 13 == 0:
                        one.silent(0.05)
                for one in held:
                    one.socket.close()
                wait(lambda: metric("subscription_queries_active") == 0, "reads to end")

            # What is hostile in one is data, there and in the others.
            names = ["u'; DROP TABLE item; --", '{"},{', "\\", "NULL", "$1", "é,\n\t\"", "u1", "u2"]
            held = [client(address, bearer("u1", "user")) for _ in names]
            for one, name in zip(held, names):
                one.subscribe("s", "subscription ($v: String!) { item(where: {label: {_eq: $v}}) { label } }", variables={"v": name})
                assert one.next("s") == {"data": {"item": []}}
            time.sleep(1)
            for one, name in zip(held, names):
                quoted = "'" + name.replace("'", "''") + "'"
                sql(f"UPDATE item SET label = {quoted} WHERE id = 1")
                assert one.next("s") == {"data": {"item": [{"label": name}]}}, name
                time.sleep(0.4)
                sql("UPDATE item SET label = 'other' WHERE id = 1")
                assert one.next("s") == {"data": {"item": []}}, name
            for one in held:
                one.silent(0.05)

            # One statement for all that does not come back holds nobody up for
            # long: they are read one by one until it is tried again.
            blocked = subprocess.Popen(["docker", "exec", db, "psql", "-qAt", "-U", "pggql", "-c", "BEGIN; LOCK TABLE item; SELECT pg_sleep(7); COMMIT"])
            blocked.wait()
            sql("UPDATE item SET label = 'u1' WHERE id = 1")
            assert held[6].next("s") == {"data": {"item": [{"label": "u1"}]}}
            assert "read one by one" in metric.log.read_text()
            sql("UPDATE item SET label = 'a' WHERE id = 1")
            for one in held:
                one.socket.close()
            wait(lambda: metric("subscription_queries_active") == 0, "reads to end")

        # Another revision holds for a subscription already made: rows two
        # callers shared are told apart, and a role that goes takes its own.
        with serve() as (address, metric):
            root = f"http://127.0.0.1:{metric.management}/revision"

            def activate(declared):
                status, found = request(root, admin, {"metadata": declared, "expected": revision(), "allow_breaking": True})
                assert status == 200, found

            def revision():
                return request(root, admin)[1]["revision"]

            one, two = client(address, bearer("u1", "app")), client(address, bearer("u2", "app"))
            for held in (one, two):
                held.subscribe("s", "subscription { notice { id } }")
                assert held.next("s") == {"data": {"notice": [{"id": 1}]}}
            assert metric("subscription_queries_active") == 1
            sql("ALTER TABLE notice ADD owner text NOT NULL DEFAULT 'u2'")
            activate(metadata({"owner": {"_eq": {"session": "x-hasura-user-id"}}}))
            assert one.next("s") == {"data": {"notice": []}}
            two.silent(0.5)
            assert metric("subscription_queries_active") == 2
            sql("INSERT INTO notice VALUES (2, 'x', 'u1')")
            assert one.next("s") == {"data": {"notice": [{"id": 2}]}}
            two.silent(0.4)
            activate(metadata(roles=("user",)))
            for held in (one, two):
                found = held.read()
                assert found["type"] == "error" and found["id"] == "s", found
            assert metric("subscriptions_active") == 0

        # Known by the upgrade itself, as a server or a cookie is.
        with serve(PG_GQL_CORS_ORIGINS="https://app.test") as (address, metric):
            named = Client(address, {**admin, "X-Hasura-Role": "user", "X-Hasura-User-Id": "u2", "Origin": "https://app.test"})
            # The first message cannot say otherwise.
            named.send({"type": "connection_init", "payload": {"headers": {"x-hasura-user-id": "u1", "X-Hasura-Role": "admin"}}})
            assert named.read() == {"type": "connection_ack"}
            named.subscribe("s", "subscription { item { id } }")
            assert named.next("s") == {"data": {"item": [{"id": 2}]}}

        # A browser sends its cookie for any site that asks, so a cookie alone,
        # without a site that is allowed, reads nothing.
        with serve(PG_GQL_JWT_HEADER='{"type": "Cookie", "name": "session"}', PG_GQL_CORS_ORIGINS="https://app.test") as (address, metric):
            jar = {"Cookie": "session=" + bearer()["Authorization"].removeprefix("Bearer ")}
            page = Client(address, {**jar, "Origin": "https://app.test"})
            page.send({"type": "connection_init"})
            assert page.read() == {"type": "connection_ack"}
            page.subscribe("s", "subscription { item { id } }")
            assert {"id": 2} not in page.next("s")["data"]["item"]
            assert Client(address, {**jar, "Origin": "https://elsewhere.test"}).status == 403
            unnamed = Client(address, jar)
            unnamed.send({"type": "connection_init"})
            unnamed.closes(4403)

        # While who the caller is cannot be asked, what it may no longer see is
        # not sent; it is once the hook answers again.
        class Hook(http.server.BaseHTTPRequestHandler):
            up = True

            def log_message(self, *args):
                pass

            def do_GET(self):
                body = json.dumps({"X-Hasura-Role": "user", "X-Hasura-User-Id": "u1"}).encode()
                self.send_response(200 if Hook.up else 500)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        hook = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Hook)
        scope.callback(hook.shutdown)
        threading.Thread(target=hook.serve_forever, daemon=True).start()
        without = {name: None for name in ("PG_GQL_JWT_HS256_KEY", "PG_GQL_JWT_ISSUER", "PG_GQL_JWT_AUDIENCE")}
        with serve(PG_GQL_AUTH_HOOK=f"http://127.0.0.1:{hook.server_port}/", **without) as (address, metric):
            held = client(address, {"Authorization": "x"})
            held.subscribe("s", "subscription { item(where: {id: {_eq: 1}}) { label } }")
            assert held.next("s") == {"data": {"item": [{"label": "a"}]}}
            Hook.up = False
            time.sleep(31)
            sql("UPDATE item SET label = 'later' WHERE id = 1")
            held.silent(1)
            Hook.up = True
            assert held.next("s") == {"data": {"item": [{"label": "later"}]}}

        # A service that a row is joined to is told who asks, so its answer is
        # one caller's even where no rule of the role reads a claim.
        class Service(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_POST(self):
                self.rfile.read(int(self.headers["Content-Length"]))
                seen = f"{self.headers.get('x-hasura-user-id')} {self.headers.get('x-locale')}"
                body = json.dumps({"data": {"f0": seen}}).encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        service = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Service)
        scope.callback(service.shutdown)
        threading.Thread(target=service.serve_forever, daemon=True).start()
        sdl = "type Query { private(id: Int!): String }"
        joined = {**metadata(roles=["quiet", "app"]),
                  "remote_schemas": [{"name": "inbox", "url": f"http://127.0.0.1:{service.server_port}/", "sdl": sdl,
                                      "forward_client_headers": True, "roles": [{"role": "app", "sdl": sdl}]}],
                  "remote_relationships": [{"source": "notice", "name": "mine", "remote_schema": "inbox",
                                            "field": {"private": {"arguments": {"id": "$id"}}}}]}
        with serve(joined) as (address, metric):
            for user, locale in (("u1", "en"), ("u2", "en"), ("u2", "fr")):
                held = client(address, {**bearer(user, "app"), "X-Locale": locale})
                scope.callback(held.socket.close)
                held.subscribe("s", "subscription { notice(where: {id: {_eq: 1}}) { mine } }")
                found = held.next("s")
                assert found == {"data": {"notice": [{"mine": f"{user} {locale}"}]}}, found
                held.silent(0.5)
    print("subscriptions: protocol, changes, sharing, expiry, revisions, slow and stopped clients passed")


if __name__ == "__main__":
    main()
