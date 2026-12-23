"""Subscribers for the soak, and a writer whose every change they must be told.
Each keeps what it was last sent, and is asked at any time whether that is what
the database holds. A stream must bring each row once, in order."""
import http.client
import json
from pathlib import Path
import random
import sys
import threading
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "http"))
from subscriptions_e2e import client  # noqa: E402

COUNTERS = 200
SEED = f"""
CREATE TABLE counter (id int PRIMARY KEY, n int NOT NULL DEFAULT 0);
INSERT INTO counter SELECT generate_series(1, {COUNTERS});
CREATE TABLE ledger (id bigserial PRIMARY KEY, counter_id int NOT NULL);
INSERT INTO ledger (counter_id) VALUES (1);
"""
GRANTS = [{"collection": "counter", "columns": ["id", "n"], "predicate": {}, "update_columns": ["n"], "allow_aggregates": True},
          {"collection": "ledger", "columns": ["id", "counter_id"], "predicate": {}, "insert_columns": ["counter_id"]}]


class Followers:
    def __init__(self, host, secret, psql, connections=20):
        self.host, self.psql = host, psql
        self.headers = {"x-hasura-admin-secret": secret, "x-hasura-role": "user"}
        self.lock = threading.Lock()
        self.one, self.all, self.sum, self.streamed = {}, {}, {}, {}
        self.wrong, self.refused, self.updates, self.written, self.unwritten = [], 0, 0, 0, 0
        self.paused, self.idle = False, threading.Event()
        each = COUNTERS // connections
        for number in range(connections):
            held = client(host[1], self.headers)
            for counter in range(number * each + 1, (number + 1) * each + 1):
                held.subscribe(f"one {counter}", "subscription($id: Int!) { counter(where: {id: {_eq: $id}}) { n } }", variables={"id": counter})
            held.subscribe(f"all {number}", "subscription { counter(order_by: {id: asc}) { id n } }")
            held.subscribe(f"sum {number}", "subscription { counter_aggregate { aggregate { sum { n } } } }")
            held.subscribe(f"stream {number}", "subscription { ledger_stream(batch_size: 7, cursor: {initial_value: {id: 0}}) { id } }")
            threading.Thread(target=self.follow, args=(held,), daemon=True).start()
        threading.Thread(target=self.write, daemon=True).start()

    def follow(self, held):
        try:
            while True:
                opcode, data = held.raw(120)
                if opcode == 9:
                    # One that does not answer is taken to be gone.
                    held.socket.sendall(held.frame(10, data))
                    continue
                assert opcode == 1, (opcode, data)
                message = json.loads(data)
                if message["type"] == "next":
                    self.take(message["id"], message["payload"])
                else:
                    raise AssertionError(message)
        except Exception as error:
            with self.lock:
                self.wrong.append(f"a connection was lost: {type(error).__name__} {error}")

    def take(self, name, payload):
        kind, number = name.split()
        with self.lock:
            if "errors" in payload:
                # Said while the database is away. What follows must make up for it.
                self.refused += 1
                return
            self.updates += 1
            data = payload["data"]
            if kind == "one":
                self.forward(self.one, number, data["counter"][0]["n"], name)
            elif kind == "all":
                self.all[number] = {row["id"]: row["n"] for row in data["counter"]}
            elif kind == "sum":
                self.forward(self.sum, number, int(data["counter_aggregate"]["aggregate"]["sum"]["n"]), name)
            else:
                self.streamed.setdefault(number, []).extend(int(row["id"]) for row in data["ledger_stream"])

    def forward(self, held, number, value, name):
        """A counter only grows, so an older answer is a wrong one."""
        if value < held.get(number, 0):
            self.wrong.append(f"{name} went back from {held[number]} to {value}")
        held[number] = value

    def write(self):
        connection = None
        while True:
            if self.paused:
                self.idle.set()
                time.sleep(0.1)
                continue
            counter = random.randint(1, COUNTERS)
            query = f"mutation {{ update_counter(where: {{id: {{_eq: {counter}}}}}, _inc: {{n: 1}}) {{ affected_rows }} insert_ledger_one(object: {{counter_id: {counter}}}) {{ id }} }}"
            try:
                connection = connection or http.client.HTTPConnection(*self.host, timeout=40)
                connection.request("POST", "/v1/graphql", json.dumps({"query": query}), {**self.headers, "content-type": "application/json"})
                body = json.loads(connection.getresponse().read())
                assert "errors" not in body, body
                self.written += 1
            except Exception:  # The check reads what was written from the database.
                self.unwritten += 1
                connection = None
            time.sleep(0.5)

    def check(self, limit=45):
        """What is wrong once writing stops. A read that failed is tried again
        after up to 30 s."""
        self.idle.clear()
        self.paused = True
        self.idle.wait(60)
        truth = {int(line.split("|")[0]): int(line.split("|")[1]) for line in self.psql("SELECT id, n FROM counter").splitlines()}
        rows = [int(line) for line in self.psql("SELECT id FROM ledger ORDER BY id").splitlines()]
        began = time.monotonic()
        while True:
            with self.lock:
                behind = [f"one {number}: {value}, not {truth[int(number)]}" for number, value in self.one.items() if value != truth[int(number)]]
                behind += [f"all {number}" for number, value in self.all.items() if value != truth]
                behind += [f"sum {number}: {value}" for number, value in self.sum.items() if value != sum(truth.values())]
                behind += [f"stream {number}: {len(value)} rows, not {len(rows)}" for number, value in self.streamed.items() if value != rows]
                told = len(self.one) == COUNTERS and len(self.all) == len(self.sum) == len(self.streamed)
                if (not behind and told) or time.monotonic() - began > limit:
                    found = {"subscriptions": COUNTERS + 3 * len(self.all), "updates": self.updates, "refused": self.refused, "written": self.written,
                             "unwritten": self.unwritten, "caught_up_seconds": round(time.monotonic() - began, 1),
                             "wrong": self.wrong[:3] + behind[:3], "count": len(self.wrong) + len(behind) + (not told)}
                    self.wrong, self.updates, self.refused, self.written, self.unwritten = [], 0, 0, 0, 0
                    self.paused = False
                    return found
            time.sleep(0.2)
