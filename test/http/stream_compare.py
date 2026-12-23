"""`<table>_stream` subscriptions, batch by batch, beside v2's.

    zig build && python3 test/http/stream_compare.py
"""
import json
from pathlib import Path
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "test/replay"), str(ROOT / "test/http")]
import replay  # noqa: E402
from subscriptions_e2e import Client  # noqa: E402

SEED = """
CREATE TABLE event (id int PRIMARY KEY, kind text NOT NULL, at timestamptz NOT NULL DEFAULT now(), size bigint, price numeric);
INSERT INTO event SELECT i, 'k' || i % 2, timestamptz '2026-01-01' + (i / 3) * interval '1 minute', i, i * 1.5 FROM generate_series(1, 10) i;
"""
METADATA = {"version": 1, "tables": ["event"], "roles": [{"name": "user", "select": [
    {"collection": "event", "columns": ["id", "kind"], "predicate": {"kind": {"_eq": {"session": "x-hasura-kind"}}}, "limit": 3}]}]}
USER = {"x-hasura-role": "user", "x-hasura-kind": "k1"}
WHERE = "subscription($w: event_bool_exp, $c: [event_stream_cursor_input]!) { x: event_stream(batch_size: 9, where: $w, cursor: $c) { __typename kind } }"


def stream(size, cursor, select="id"):
    return f"subscription {{ event_stream(batch_size: {size}, cursor: {cursor}) {{ {select} }} }}"


# What each asks, as whom, and whether rows are written while it waits.
CASES = [
    ("in batches", stream(3, "{initial_value: {id: 0}}"), {}, False),
    ("downwards", stream(4, "{initial_value: {id: 9}, ordering: DESC}"), {}, False),
    ("ties", stream(2, '{initial_value: {at: "2026-01-01T00:00:00+00:00"}}', "id at"), {}, False),
    ("numeric", stream(4, '{initial_value: {price: "3.0"}}', "id price"), {}, False),
    ("a list", stream(4, "[{initial_value: {size: 6}, ordering: ASC}]"), {}, False),
    ("nothing yet", stream(3, "{initial_value: {id: 100}}", "id kind"), {}, True),
    ("a changed row", stream(50, "{initial_value: {id: 5}}", "id kind"), {}, True),
    ("filtered", WHERE, {}, False),
    ("a role's own", stream(9, "{initial_value: {id: 0}}", "id kind"), USER, True),
    ("a hidden column", stream(9, "{initial_value: {size: 0}}"), USER, False),
    ("no cursor", stream(4, "[]"), {}, False),
    ("a null cursor", stream(4, "[null]"), {}, False),
    ("no column", stream(4, "{initial_value: {}}"), {}, False),
    ("a null value", stream(4, "{initial_value: {id: null}}"), {}, False),
    ("two columns", stream(4, "{initial_value: {id: 1, size: 1}}"), {}, False),
    ("two cursors", stream(4, "[{initial_value: {id: 1}}, {initial_value: {size: 1}}]"), {}, False),
    ("a negative batch", stream(-1, "{initial_value: {id: 1}}"), {}, False),
    ("an empty batch", stream(0, "{initial_value: {id: 1}}"), {}, False),
]
VARIABLES = {"w": {"kind": {"_eq": "k1"}}, "c": [{"initial_value": {"id": 4}}]}
WRITE = "INSERT INTO event (id, kind) VALUES (101, 'k1'), (102, 'k0'); UPDATE event SET kind = 'k1' WHERE id = 2;"
UNDO = "DELETE FROM event WHERE id > 100; UPDATE event SET kind = 'k0' WHERE id = 2;"


def configure(metadata, admin):
    admin({"type": "pg_track_table", "args": {"source": "default", "table": "event"}})
    admin({"type": "pg_create_select_permission", "args": {"source": "default", "table": "event", "role": "user", "permission": {
        "columns": ["id", "kind"], "filter": {"kind": {"_eq": "X-Hasura-Kind"}}, "limit": 3}}})


def client(address, headers):
    opened = Client(address)
    opened.send({"type": "connection_init", "payload": {"headers": headers}})
    # v2 pings before it answers.
    while opened.read()["type"] != "connection_ack":
        pass
    return opened


def seen(held):
    """What arrives until it stops. Refusals are worded differently."""
    out, until = [], time.monotonic() + 1.6
    while True:
        try:
            found = held.read(max(0.01, until - time.monotonic()))
        except TimeoutError:
            return out
        if found["type"] == "error":
            return out + ["refused"]
        if found["type"] == "next":
            payload = found["payload"]
            for row in payload["data"].get("event_stream", []):
                # A string here, so that no digit is lost.
                if "price" in row:
                    row["price"] = float(row["price"])
            out.append(payload)
            until = time.monotonic() + 1.6


def main():
    failed = []

    def observe(urls, key, psql):
        for name, query, headers, writes in CASES:
            found = {}
            for engine, url in urls.items():
                held = client(int(url.rsplit(":", 1)[1]), {"x-hasura-admin-secret": key, **headers})
                held.subscribe("s", query, **({"variables": VARIABLES} if query is WHERE else {}))
                found[engine] = seen(held)
                if writes:
                    psql(engine, WRITE)
                    found[engine] = [found[engine], seen(held)]
                    psql(engine, UNDO)
                held.socket.close()
            same = found["hge"] == found["zig"]
            print(f"{name}: {'same' if same else 'DIFFERS'}")
            if not same:
                failed.append((name, found))

    replay.run_engines([], METADATA, SEED, configure, observe=observe)
    for name, found in failed:
        print(name, json.dumps(found, indent=1))
    assert not failed, f"{len(failed)} differ"
    print("streams compared with v2: OK")


if __name__ == "__main__":
    main()
