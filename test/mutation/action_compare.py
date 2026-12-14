"""Actions (G5.01): one handler behind v2 and pg-gql. Both send it the same
payloads and give the client the same answers.

    zig build && python3 test/mutation/action_compare.py
"""
import contextlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import sys
import threading

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test/replay", "test/query"):
    sys.path.insert(0, str(ROOT / directory))
import replay  # noqa: E402
from query_compare import same  # noqa: E402

SEED = "CREATE TABLE todo (id serial PRIMARY KEY, title text);"
CALLS = []

ORDER = {"id": 7, "total": "12.50", "status": "PAID", "lines": [{"sku": "a", "qty": 2}], "secret": "dropped"}
# What the handler says when the sku asks for it.
BEHAVIOURS = {
    "refuse": (400, {"message": "out of stock", "extensions": {"code": "stock", "sku": "a"}}),
    "refuse_code": (409, {"message": "out of stock", "code": "stock"}),
    "refuse_bare": (400, {"message": "no"}),
    "refuse_text": (400, "nope"),
    "broken": (500, {"oops": 1}),
    "missing": (200, {"id": 7, "lines": []}),
    "wrong": (200, dict(ORDER, id="seven")),
    "status": (200, dict(ORDER, status="LOST")),
    "list": (200, [ORDER]),
    "nothing": (200, None),
}


class Handler(BaseHTTPRequestHandler):
    """The engine is named by the last path part."""

    def log_message(self, *args):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        CALLS.append({"engine": self.path.rsplit("/", 1)[1], "body": body,
                      "static": self.headers.get("x-static"), "custom": self.headers.get("x-custom"),
                      "admin": self.headers.get("x-hasura-admin-secret")})
        name, given = body["action"]["name"], body["input"]
        if name == "get_profile":
            status, answer = 200, {"id": given["id"], "name": "n%d" % given["id"], "tags": [{"label": "x"}]}
        else:
            status, answer = BEHAVIOURS.get(given["order"]["sku"], (200, ORDER))
        data = json.dumps(answer).encode()
        with contextlib.suppress(OSError):
            self.send_response(status)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)


TYPES = [
    {"name": "Status", "kind": "enum", "values": ["NEW", "PAID"]},
    {"name": "Money", "kind": "scalar"},
    {"name": "NoteInput", "kind": "input", "fields": [{"name": "text", "type": "String!"}]},
    {"name": "OrderInput", "kind": "input", "fields": [
        {"name": "sku", "type": "String!"}, {"name": "qty", "type": "Int!"}, {"name": "notes", "type": "[NoteInput!]"}]},
    {"name": "Line", "kind": "object", "fields": [{"name": "sku", "type": "String!"}, {"name": "qty", "type": "Int!"}]},
    {"name": "Tag", "kind": "object", "fields": [{"name": "label", "type": "String!"}]},
    {"name": "Profile", "kind": "object", "fields": [
        {"name": "id", "type": "Int!"}, {"name": "name", "type": "String!"}, {"name": "nickname", "type": "String"},
        {"name": "tags", "type": "[Tag!]"}]},
    {"name": "OrderResult", "kind": "object", "fields": [
        {"name": "id", "type": "Int!"}, {"name": "total", "type": "Money"}, {"name": "status", "type": "Status!"},
        {"name": "lines", "type": "[Line!]!"}]},
]
ACTIONS = [
    {"name": "get_profile", "operation": "query", "arguments": [{"name": "id", "type": "Int!"}],
     "output": "Profile!", "roles": ["user", "reader"]},
    {"name": "place_order", "operation": "mutation", "arguments": [{"name": "order", "type": "OrderInput!"}],
     "output": "OrderResult", "roles": ["user"], "forward_client_headers": True,
     "headers": [{"name": "x-static", "value": "s"}]},
]


def who(role):
    return {"x-hasura-role": role, "x-hasura-user-id": "u1", "x-custom": "c"}


def case(name, query, role="user", **variables):
    return dict(name=name, query=query, headers=who(role), **({"variables": variables} if variables else {}))


def order(sku, role="user", name=None):
    return case(name or sku, 'mutation { place_order(order: {sku: "%s", qty: 1}) { id total status lines { sku qty } } }' % sku, role)


# Answers and handler calls must be the same.
CASES = [
    case("query", "{ get_profile(id: 1) { id name nickname tags { label } } }"),
    case("aliases", "{ p: get_profile(id: 2) { __typename who: name tags { __typename label } } q: get_profile(id: 3) { id } }"),
    case("variable", "query($i: Int!) { get_profile(id: $i) { id } }", i=4),
    case("fragment", "query { get_profile(id: 5) { ...P } } fragment P on Profile { id name }"),
    case("reader", "{ get_profile(id: 6) { id } }", "reader"),
    case("operator", "{ get_profile(id: 8) { id } }", "admin"),
    case("mutation", 'mutation { place_order(order: {sku: "a", qty: 2, notes: [{text: "x"}]}) { id total status lines { sku qty } } }'),
    case("mutation variable", "mutation($o: OrderInput!) { place_order(order: $o) { id } }", o={"sku": "b", "qty": 3}),
    case("two mutations", 'mutation { a: place_order(order: {sku: "c", qty: 1}) { id } b: place_order(order: {sku: "d", qty: 1}) { status } }'),
    order("refuse"),
    order("refuse_code"),
    order("refuse_bare"),
    order("nothing"),
]
# Both refuse with no data and make the same calls; only the wording differs.
REFUSED = [
    order("refuse_text"),
    order("broken"),
    order("missing"),
    order("list"),
    order("a", "reader", "not permitted"),
    case("bad input", 'mutation { place_order(order: {sku: "a", qty: "x"}) { id } }'),
    case("unknown field", "{ get_profile(id: 1) { absent } }"),
    case("missing argument", "{ get_profile { id } }"),
    case("second fails", 'mutation { a: place_order(order: {sku: "e", qty: 1}) { id } b: place_order(order: {sku: "refuse", qty: 1}) { id } }'),
]


# v2 hands the client a value its declared type forbids; pg-gql refuses it.
STRICTER = [order("wrong"), order("status")]


KEYED = order("g", name="keyed")
KEYED["headers"] = dict(KEYED["headers"], **{"idempotency-key": "k-1"})


def refused(body):
    return bool(body.get("errors")) and body.get("data") is None


def main():
    # Docker Desktop reaches loopback; on Linux v2 arrives at the gateway address.
    server = ThreadingHTTPServer(("0.0.0.0" if sys.platform == "linux" else "127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    handler_port = server.server_address[1]

    def configure(_, admin):
        def call(kind, **args):
            admin({"type": kind, "args": args})

        call("pg_track_table", source="default", table="todo")
        for role in ("user", "reader"):
            call("pg_create_select_permission", source="default", table="todo", role=role,
                 permission={"columns": "*", "filter": {}})
        by_kind = {kind: [t for t in TYPES if t["kind"] == kind] for kind in ("input", "object", "scalar", "enum")}
        call("set_custom_types",
             input_objects=[{"name": t["name"], "fields": t["fields"]} for t in by_kind["input"]],
             objects=[{"name": t["name"], "fields": t["fields"]} for t in by_kind["object"]],
             scalars=[{"name": t["name"]} for t in by_kind["scalar"]],
             enums=[{"name": t["name"], "values": [{"value": v} for v in t["values"]]} for t in by_kind["enum"]])
        for action in ACTIONS:
            definition = {"kind": "synchronous", "type": action["operation"], "arguments": action["arguments"],
                          "output_type": action["output"],
                          # v2 runs in a container, pg-gql beside this script.
                          "handler": f"http://host.docker.internal:{handler_port}/hasura",
                          "forward_client_headers": action.get("forward_client_headers", False),
                          "headers": action.get("headers", [])}
            call("create_action", name=action["name"], definition=definition)
            for role in action["roles"]:
                call("create_action_permission", action=action["name"], role=role)

    def prepare(admin, environment):
        roles = [{"name": role, "select": [{"collection": "todo", "columns": ["id", "title"], "predicate": {}}]}
                 for role in ("user", "reader")]
        actions = [dict(a, url=f"http://127.0.0.1:{handler_port}/zig") for a in ACTIONS]
        return {"version": 1, "tables": ["todo"], "roles": roles, "action_types": TYPES, "actions": actions}

    calls = {}
    original = replay.post

    def post(url, body, headers):
        start = len(CALLS)
        answer = original(url, body, headers)
        for found in CALLS[start:]:
            calls.setdefault((body["query"], headers.get("x-hasura-role"), found["engine"]), []).append(found)
        return answer

    replay.post = post
    try:
        observed = replay.run_engines(CASES + REFUSED + STRICTER + [KEYED], None, SEED, configure, prepare)
    finally:
        replay.post = original
        server.shutdown()

    failed = []
    for spec in CASES + REFUSED + STRICTER:
        result = observed[spec["name"]]
        old, new = result["hasura"]["body"], result["zig"]["body"]
        key = (spec["query"], spec["headers"]["x-hasura-role"])
        made = {engine: [{k: v for k, v in c.items() if k != "engine"} for c in calls.get((*key, engine), [])]
                for engine in ("hasura", "zig")}
        if spec in CASES:
            agree = same(old, new)
        else:
            agree = refused(new) and (refused(old) if spec in REFUSED else bool(old.get("data")))
        if not agree or made["hasura"] != made["zig"]:
            failed.append(spec["name"])
            print(spec["name"], old, new, made["hasura"], made["zig"], sep="\n  ")
    assert not failed, failed
    # pg-gql alone: it keeps no receipt for an action, so it takes no key.
    keyed = observed[KEYED["name"]]["zig"]["body"]
    assert "Idempotency-Key" in keyed["errors"][0]["message"], keyed
    assert not calls.get((KEYED["query"], "user", "zig")), "the handler was called"
    total = sum(len(v) for k, v in calls.items() if k[2] == "zig")
    assert total >= 20, total
    assert not any(c["admin"] for c in CALLS)
    print(f"actions passed: {len(CASES)} requests answer as v2, {len(REFUSED)} refused by both, "
          f"{len(STRICTER)} refused only by pg-gql, {total} calls alike")


if __name__ == "__main__":
    main()
