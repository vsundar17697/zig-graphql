"""`<table>_stream` subscriptions: every row past a cursor, once and in order,
whoever shares the read, lags behind, or loses the database.

    zig build && python3 test/http/streams_e2e.py
"""
import contextlib
import json
import re
import secrets
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "test/replay"), str(ROOT / "test/http")]
from auth_e2e import request  # noqa: E402
from replay import POSTGRES, bind, docker, free_port, http_ok, port, wait  # noqa: E402
from subscriptions_e2e import client  # noqa: E402

SEED = """
CREATE TABLE owner (name text PRIMARY KEY);
INSERT INTO owner VALUES ('u1'), ('u2'), ('u9');
CREATE TABLE event (id int PRIMARY KEY, owner text NOT NULL DEFAULT 'u1' REFERENCES owner, kind text, at timestamptz NOT NULL DEFAULT now(),
    size bigint, price numeric, body text NOT NULL DEFAULT '');
INSERT INTO event (id, owner, kind, at, size, price)
    SELECT i, 'u' || (i % 2 + 1), CASE WHEN i % 3 <> 0 THEN 'k' || i % 3 END, timestamptz '2026-01-01' + (i / 3) * interval '0.000001 s',
        9007199254740990 + i, i / 7.0 FROM generate_series(1, 10) i;
CREATE TABLE entry (id int PRIMARY KEY);
CREATE TABLE entry_stream (id int PRIMARY KEY);
"""
OWN = {"owner": {"_eq": {"session": "x-hasura-user-id"}}}


def metadata(columns=("id", "body")):
    return {"version": 1, "tables": ["owner", "event", "entry", "entry_stream"], "relationships": [
        {"name": "ownerRow", "source": "event", "target": "owner", "kind": "object", "columns": [{"source": "owner", "target": "name"}]}], "roles": [
        {"name": "user", "select": [{"collection": "event", "columns": list(columns), "predicate": OWN, "limit": 2}]},
        {"name": "all", "select": [{"collection": "event", "columns": ["id", "body"], "predicate": {}}]},
        {"name": "live", "select": [{"collection": "event", "columns": ["id"], "predicate": {}, "subscription_root_fields": ["select"]}]},
        {"name": "stream", "select": [{"collection": "event", "columns": ["id"], "predicate": {}, "subscription_root_fields": ["select_stream"]}]}],
        "root_fields": {"event": {"select_stream": "events"}}}


def main():
    password, secret = secrets.token_hex(24), secrets.token_hex(32)
    admin = {"X-Hasura-Admin-Secret": secret}

    def role(name, user="u1"):
        return {**admin, "X-Hasura-Role": name, "X-Hasura-User-Id": user}

    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        db = docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + password, POSTGRES)
        scope.callback(docker, "rm", "-f", "-v", db)
        wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0, "PostgreSQL")

        def sql(text):
            subprocess.run(["docker", "exec", "-i", db, "psql", "-qAt", "-v", "ON_ERROR_STOP=1", "-U", "pggql"],
                           input=text, text=True, capture_output=True, check=True)

        sql(SEED)
        bind("pggql", "127.0.0.1", port(db, 5432), "pggql", password)
        listen, management = free_port(), free_port()
        declared, log = Path(directory) / "metadata.json", Path(directory) / "log"
        declared.write_text(json.dumps(metadata()))
        with log.open("w") as sink:
            process = subprocess.Popen([str(ROOT / "zig-out/bin/pg-gql-server")], stdout=sink, stderr=sink, env={
                "PG_GQL_DB_PORT": port(db, 5432), "PG_GQL_DB_PASSWORD": password, "PG_GQL_ADMIN_SECRET": secret,
                "PG_GQL_METADATA_FILE": str(declared), "PG_GQL_LISTEN_PORT": listen, "PG_GQL_MANAGEMENT_PORT": management,
                "PG_GQL_SUBSCRIPTION_INTERVAL_MS": "100"})
        scope.callback(process.kill)
        wait(lambda: process.poll() is not None or http_ok(f"http://127.0.0.1:{listen}/readyz"), "server")
        assert process.poll() is None, log.read_text()
        address = int(listen)

        def metric(name):
            with urllib.request.urlopen(f"http://127.0.0.1:{management}/metrics") as response:
                return int(re.search(rf"^pg_gql_{name} (\d+)$", response.read().decode(), re.M)[1])

        def batches(held, name="s", field="events", wanted=10):
            found = []
            while sum(map(len, found)) < wanted:
                found.append([row["id"] for row in held.next(name)["data"][field]])
            return found

        def stream(cursor, size=4, where="", select="id"):
            return f"subscription {{ events(batch_size: {size}, cursor: {cursor}{where}) {{ {select} }} }}"

        one = client(address, admin)

        # Batch by batch, either way, and then each new row.
        one.subscribe("s", stream("{initial_value: {id: 0}}"))
        assert batches(one) == [[1, 2, 3, 4], [5, 6, 7, 8], [9, 10]]
        one.silent(0.4)
        sql("INSERT INTO event (id) VALUES (11)")
        assert one.next("s") == {"data": {"events": [{"id": 11}]}}
        # A row that changes behind the cursor is not new.
        sql("UPDATE event SET body = 'x' WHERE id = 3; DELETE FROM event WHERE id = 11")
        one.silent(0.4)
        one.send({"id": "s", "type": "complete"})
        one.subscribe("down", stream("[{initial_value: {id: 8}, ordering: DESC}]"))
        assert batches(one, "down", wanted=7) == [[7, 6, 5, 4], [3, 2, 1]]
        one.send({"id": "down", "type": "complete"})

        # Rows that share the cursor's value come together, so none is passed
        # over; and values a double or a millisecond would round stay apart.
        one.subscribe("tied", stream('{initial_value: {at: "2025-01-01"}}', 1))
        assert [sorted(batch) for batch in batches(one, "tied")] == [[1, 2], [3, 4, 5], [6, 7, 8], [9, 10]]
        one.send({"id": "tied", "type": "complete"})
        for column, start in (("size", '"9007199254740991"'), ("price", 0)):
            one.subscribe(column, stream(f"{{initial_value: {{{column}: {start}}}}}", 1))
            assert batches(one, column, wanted=9)[0:3] == ([[2], [3], [4]] if column == "size" else [[1], [2], [3]]), column
            one.send({"id": column, "type": "complete"})
            wait(lambda: metric("subscriptions_active") == 0, "it to end")
            with contextlib.suppress(TimeoutError):
                while True:
                    one.read(0.2)

        # What else is asked for holds, and what is read to follow it is not shown.
        one.subscribe("s", stream("{initial_value: {id: 9}}", select="id by: ownerRow { __typename name }"))
        assert one.next("s") == {"data": {"events": [{"id": 10, "by": {"__typename": "owner", "name": "u1"}}]}}
        one.send({"id": "s", "type": "complete"})
        one.subscribe("s", "subscription Named($where: event_bool_exp, $from: [event_stream_cursor_input]!) "
                           "{ mine: events(batch_size: 9, where: $where, cursor: $from) { __typename kind } }",
                      variables={"where": {"kind": {"_eq": "k1"}}, "from": [{"initial_value": {"id": 4}}]})
        found = one.next("s")
        assert found == {"data": {"mine": [{"__typename": "event", "kind": "k1"}] * 2}}, found
        # The same answer again is still another row.
        sql("INSERT INTO event (id, kind) VALUES (12, 'k1')")
        assert one.next("s") == {"data": {"mine": [{"__typename": "event", "kind": "k1"}]}}
        sql("INSERT INTO event (id, kind) VALUES (13, 'k1')")
        assert one.next("s") == {"data": {"mine": [{"__typename": "event", "kind": "k1"}]}}
        sql("DELETE FROM event WHERE id > 10")
        one.send({"id": "s", "type": "complete"})

        for wrong in ("[]", "[null]", "{initial_value: {}}", "{initial_value: {id: null}}", "{initial_value: {id: 1, size: 1}}",
                      "[{initial_value: {id: 1}}, {initial_value: {size: 1}}]", "{initial_value: {absent: 1}}",
                      '{initial_value: {id: 1}, ordering: "UP"}'):
            one.subscribe("bad", stream(wrong))
            found = one.read()
            assert found["type"] == "error" and found["payload"][0]["message"], (wrong, found)
        # What only PostgreSQL can refuse is told as a failed read is.
        one.subscribe("late", stream('{initial_value: {at: "soon"}}'))
        assert one.next("late")["errors"][0]["extensions"]["code"] == "data-exception"
        one.silent(0.4)
        one.send({"id": "late", "type": "complete"})
        for query in ("subscription { event_stream(batch_size: 1, cursor: {initial_value: {id: 1}}) { id } }",
                      stream("{initial_value: {id: 1}}", -1), "subscription { events(cursor: {initial_value: {id: 1}}) { id } }",
                      "{ events(batch_size: 1, cursor: {initial_value: {id: 1}}) { id } }"):
            one.subscribe("bad", query)
            assert one.read()["type"] == "error", query
        # A table of that name keeps it.
        one.subscribe("table", "subscription { entry_stream { id } }")
        assert one.next("table") == {"data": {"entry_stream": []}}

        # A role streams its own rows, as many at once as it may read, along
        # the columns it sees.
        own, other = client(address, role("user", "u1")), client(address, role("user", "u2"))
        for held, expected in ((own, [[2, 4], [6, 8], [10]]), (other, [[1, 3], [5, 7], [9]])):
            held.subscribe("s", stream("{initial_value: {id: 0}}", 9))
            assert batches(held, wanted=5) == expected
            held.subscribe("hidden", stream("{initial_value: {size: 0}}"))
            assert held.read()["type"] == "error"
        for name, wanted in (("live", ["event"]), ("stream", ["events"])):
            held = client(address, role(name))
            held.subscribe("s", "{ __schema { subscriptionType { fields { name } } } }")
            assert [field["name"] for field in held.next("s")["data"]["__schema"]["subscriptionType"]["fields"]] == wanted
            held.read()
            held.subscribe("s", stream("{initial_value: {id: 9}}"))
            assert held.read()["type"] == ("error" if name == "live" else "next")
            held.socket.close()
        own.socket.close()
        other.socket.close()
        one.socket.close()
        wait(lambda: metric("subscriptions_active") == 0 and metric("subscription_queries_active") == 0, "all to end")

        # Wherever each started, those that have got as far share one read.
        crowd = [client(address, role("all", f"u{n}")) for n in range(20)]
        for n, held in enumerate(crowd):
            held.subscribe("s", "subscription($from: Int!) { events(batch_size: 3, cursor: {initial_value: {id: $from}}) { id } }", variables={"from": n % 10})
            assert sum(batches(held, wanted=10 - n % 10), []) == list(range(n % 10 + 1, 11))
        assert metric("subscriptions_active") == 20 and metric("subscription_queries_active") == 1
        sql("INSERT INTO event (id) SELECT i FROM generate_series(11, 14) i")
        for held in crowd:
            assert batches(held, wanted=4) == [[11, 12, 13], [14]]
        assert metric("subscription_queries_active") == 1

        # One that lags misses nothing, and holds up nobody.
        lagging = client(address, role("all"), receive=4096)
        lagging.subscribe("s", stream("{initial_value: {id: 14}}", 1, select="id body"))
        crowd[0].subscribe("large", stream("{initial_value: {id: 14}}", 1, select="id body"))
        sql("INSERT INTO event (id, body) SELECT i, repeat('x', 4000000) FROM generate_series(15, 20) i")
        started = time.monotonic()
        found = {"s": [], "large": []}
        while any(len(rows) < 6 for rows in found.values()):
            message = crowd[0].read()
            found[message["id"]] += [row["id"] for row in message["payload"]["data"]["events"]]
        assert found == {"s": list(range(15, 21)), "large": list(range(15, 21))}, found
        assert time.monotonic() - started < 8
        assert sum(batches(lagging, wanted=6), []) == list(range(15, 21))
        lagging.socket.close()
        crowd[0].send({"id": "large", "type": "complete"})

        # Nor does one whose reads failed for a while, and lost their connection.
        sql("ALTER TABLE event RENAME TO away")
        # Each is told of the failure.
        for held in crowd[1:]:
            while "errors" not in held.next("s"):
                pass
        sql("ALTER TABLE away RENAME TO event; SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE pid <> pg_backend_pid() AND datname = 'pggql'")
        sql("INSERT INTO event (id) SELECT i FROM generate_series(21, 26) i")
        for held in crowd[1:]:
            rows, deadline = [], time.monotonic() + 20
            while [row for row in rows if row > 20] != list(range(21, 27)):
                found = held.next("s", 20)
                assert time.monotonic() < deadline, found
                rows += [row["id"] for row in (found.get("data") or {}).get("events") or []]

        # Another revision holds from the cursor on, and ends one that may no
        # longer follow it.
        root = f"http://127.0.0.1:{management}/revision"
        last = client(address, role("user", "u1"))
        last.subscribe("s", stream("{initial_value: {id: 26}}"))
        changed = metadata()
        changed["roles"][1]["select"][0]["predicate"] = {"owner": {"_eq": "u9"}}
        changed["roles"][0]["select"][0]["columns"] = ["body"]
        status, answer = request(root, admin, {"metadata": changed, "expected": request(root, admin)[1]["revision"], "allow_breaking": True})
        assert status == 200, answer
        assert last.read()["type"] == "error"
        sql("INSERT INTO event (id, owner) VALUES (27, 'u1'), (28, 'u9')")
        for held in crowd[1:]:
            assert held.next("s") == {"data": {"events": [{"id": 28}]}}

        process.terminate()
        code = process.wait(timeout=20)
        text = log.read_text()
        assert code == 0 and "panic" not in text and "leaked" not in text, (code, text[-4000:])
    print("streams: OK")


if __name__ == "__main__":
    main()
