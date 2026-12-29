"""Actions (G5.01): one handler behind v2 and pg-gql. Both send it the same
payloads and give the client the same answers.

    zig build && python3 test/mutation/action_compare.py
"""
import contextlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import threading
import time
import uuid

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
                      "static": self.headers.get("x-static"), "custom": self.headers.get("x-custom"), "dnt": self.headers.get("dnt"),
                      "admin": self.headers.get("x-hasura-admin-secret")})
        name, given = body["action"]["name"], body["input"]
        if name == "sign_in":
            status, answer = 200, {"label": given["user"]}
        elif name == "get_profile":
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
    {"name": "sign_in", "operation": "mutation", "arguments": [{"name": "user", "type": "String!"}, {"name": "extra", "type": "Money"}],
     "output": "Tag!", "roles": ["guest"]},
    {"name": "reserve", "operation": "mutation", "kind": "asynchronous", "arguments": [{"name": "order", "type": "OrderInput!"}],
     "output": "OrderResult", "roles": ["user"], "forward_client_headers": True,
     "headers": [{"name": "x-static", "value": "s"}]},
    {"name": "place_order", "operation": "mutation", "arguments": [{"name": "order", "type": "OrderInput!"}],
     "output": "OrderResult", "roles": ["user"], "forward_client_headers": True,
     "headers": [{"name": "x-static", "value": "s"}]},
]


def who(role):
    return {"x-hasura-role": role, "x-hasura-user-id": "u1", "x-custom": "c", "dnt": "1"}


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
    case("guest", 'mutation { sign_in(user: "g") { label } }', "guest"),
    case("scalar object", 'mutation { sign_in(user: "g", extra: {cents: [1, null]}) { label } }', "guest"),
    case("scalar variable", "mutation($e: Money) { sign_in(user: \"g\", extra: $e) { label } }", "guest", e={"cents": 1}),
    case("explicit null", 'mutation { sign_in(user: "g", extra: null) { label } }', "guest"),
    case("unset variable", "mutation($e: Money) { sign_in(user: \"g\", extra: $e) { label } }", "guest"),
    case("unset variable inside", 'mutation($n: [NoteInput!]) { place_order(order: {sku: "u", qty: 1, notes: $n}) { id } }'),
    case("unset variable in a list", 'mutation($n: NoteInput) { place_order(order: {sku: "u", qty: 1, notes: [$n]}) { id } }'),
    case("one for a list", 'mutation { place_order(order: {sku: "l", qty: 1, notes: {text: "one"}}) { id } }'),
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


def imported(admin, environment, handler_port):
    """pg-gql's metadata, made by its importer from what v2 exports."""
    exported = admin({"type": "export_metadata", "args": {}})
    exported = json.loads(json.dumps(exported).replace(f"host.docker.internal:{handler_port}/hasura",
                                                       f"127.0.0.1:{handler_port}/zig"))
    exported = exported.get("metadata", exported)
    with tempfile.TemporaryDirectory() as directory:
        source, snapshot, native = (Path(directory) / n for n in ("export.json", "catalog.json", "native.json"))
        source.write_text(json.dumps(exported))
        subprocess.run([ROOT / "zig-out/bin/pg-gql-server"], check=True, stderr=subprocess.DEVNULL, timeout=60,
                       env=dict(environment, PG_GQL_EXPORT_SCHEMA_FILE=str(snapshot)))
        done = subprocess.run([ROOT / "zig-out/bin/pg-gql", "import", source, snapshot, native],
                              capture_output=True, text=True, timeout=60)
        assert done.returncode == 0, done.stdout + done.stderr
        return json.loads(native.read_text())


# Saved operations over actions, and what a REST client sends each.
SAVED = [
    ("sign-in", "mutation($user: String!) { sign_in(user: $user) { label } }"),
    ("order", "mutation($order: OrderInput!) { place_order(order: $order) { id status } }"),
]
SAVED_CASES = [
    dict(name="saved", query="sign-in", headers=who("guest"), variables={"user": "s"}),
    dict(name="saved refused", query="order", headers=who("user"), variables={"order": {"sku": "refuse", "qty": 1}}),
]


# Asynchronous calls: submit, then read until the handler has answered.
RESULT = 'query { reserve(id: "%s") { __typename id created_at errors output { id total status lines { sku qty } } } }'
DEFERRED = [dict(name="later " + sku, query="LATER " + sku, headers=who("user"))
            for sku in ("a", "refuse", "refuse_code", "refuse_bare", "broken", "missing", "wrong")]
# What the result type looks like to a client.
SHAPE = dict(name="shape", unordered=True, headers=who("user"), query='''{
  result: __type(name: "reserve") { kind fields { name type { kind name ofType { kind name } } } }
  absent: __type(name: "place_order") { kind }
  q: __type(name: "query_root") { fields { name args { name type { kind ofType { name } } } type { kind name ofType { name } } } }
  m: __type(name: "mutation_root") { fields { name type { kind name ofType { kind name } } } }
}''')


def deferred(send, url, sku, headers):
    submitted = send(url, {"query": 'mutation { reserve(order: {sku: "%s", qty: 1}) }' % sku}, headers)
    ident = submitted["body"]["data"]["reserve"]
    uuid.UUID(ident)
    deadline = time.time() + 30
    while True:
        answer = send(url, {"query": RESULT % ident}, headers)
        found = answer["body"]["data"]["reserve"]
        if found["output"] is not None or found["errors"] is not None:
            break
        assert time.time() < deadline, (sku, found)
        time.sleep(0.2)
    assert found.pop("id") == ident
    assert re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?(Z|\+00:00)", found.pop("created_at")), found
    return answer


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
                 permission={"columns": ["id", "title"], "filter": {}})
        by_kind = {kind: [t for t in TYPES if t["kind"] == kind] for kind in ("input", "object", "scalar", "enum")}
        call("set_custom_types",
             input_objects=[{"name": t["name"], "fields": t["fields"]} for t in by_kind["input"]],
             objects=[{"name": t["name"], "fields": t["fields"]} for t in by_kind["object"]],
             scalars=[{"name": t["name"]} for t in by_kind["scalar"]],
             enums=[{"name": t["name"], "values": [{"value": v} for v in t["values"]]} for t in by_kind["enum"]])
        for action in ACTIONS:
            definition = {"kind": action.get("kind", "synchronous"), "type": action["operation"], "arguments": action["arguments"],
                          "output_type": action["output"],
                          # v2 runs in a container, pg-gql beside this script.
                          "handler": f"http://host.docker.internal:{handler_port}/hasura",
                          "forward_client_headers": action.get("forward_client_headers", False),
                          "headers": action.get("headers", [])}
            call("create_action", name=action["name"], definition=definition)
            for role in action["roles"]:
                call("create_action_permission", action=action["name"], role=role)
        saved = [{"name": name, "query": query} for name, query in SAVED]
        call("create_query_collection", name="allowed-queries", definition={"queries": saved})
        for name, _ in SAVED:
            call("create_rest_endpoint", name=name, url=name, methods=["POST"],
                 definition={"query": {"collection_name": "allowed-queries", "query_name": name}})

    def prepare(admin, environment):
        native = imported(admin, environment, handler_port)
        assert {a["name"] for a in native["actions"]} == {a["name"] for a in ACTIONS}, native["actions"]
        return native

    calls = {}
    original = replay.post

    def post(url, body, headers):
        start = len(CALLS)
        saved = body.get("query") if body.get("query") in dict(SAVED) else None
        if body.get("query", "").startswith("LATER "):
            answer = deferred(original, url, body["query"].split()[1], headers)
        elif saved:
            # The call a REST client makes: v2's path, then where it moved.
            base = url.removesuffix("/v1/graphql")
            answer = original(f"{base}/api/rest/{saved}", body["variables"], headers)
            if answer["status"] == 404:
                answer = original(f"{base}/api/v1/{saved}", body["variables"], headers)
        else:
            answer = original(url, body, headers)
        for found in CALLS[start:]:  # the metadata API posts here too, and calls nothing
            calls.setdefault((body["query"], headers.get("x-hasura-role"), found["engine"]), []).append(found)
        return answer

    replay.post = post
    try:
        observed = replay.run_engines(CASES + REFUSED + STRICTER + [KEYED] + SAVED_CASES + DEFERRED + [SHAPE], None, SEED, configure, prepare)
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
    assert same(observed["shape"]["hasura"]["body"], observed["shape"]["zig"]["body"]), observed["shape"]
    for spec in DEFERRED:
        sku = spec["query"].split()[1]
        old, new = (observed[spec["name"]][e]["body"]["data"]["reserve"] for e in ("hasura", "zig"))
        made = {engine: [{k: v for k, v in c.items() if k != "engine"}
                         for c in calls.get((spec["query"], "user", engine), [])] for engine in ("hasura", "zig")}
        assert made["hasura"] == made["zig"] and len(made["zig"]) == 1, (sku, made)
        if sku == "missing":
            # The same failure, told in other words.
            assert old["output"] is new["output"] is None and old["errors"]["code"] == new["errors"]["code"], (old, new)
        elif sku == "wrong":
            assert old["output"] and new["output"] is None and new["errors"], (old, new)
        else:
            assert same(old, new), (sku, old, new)
    for spec in SAVED_CASES:
        sent = {engine: [c["body"]["input"] for c in calls.get((spec["query"], spec["headers"]["x-hasura-role"], engine), [])]
                for engine in ("hasura", "zig")}
        assert sent["hasura"] == sent["zig"] and sent["zig"], (spec["name"], sent)
    # v2 wraps the value under the root field; /api/v1/ answers the value.
    saved = observed["saved"]
    assert saved["hasura"]["body"] == {"sign_in": saved["zig"]["body"]}, saved
    refusal = observed["saved refused"]
    assert refusal["hasura"]["status"] >= 400 and refusal["zig"]["status"] >= 400, refusal
    assert refusal["zig"]["body"]["detail"] == "out of stock", refusal
    # pg-gql alone: it keeps no receipt for an action, so it takes no key.
    keyed = observed[KEYED["name"]]["zig"]["body"]
    assert "Idempotency-Key" in keyed["errors"][0]["message"], keyed
    assert not calls.get((KEYED["query"], "user", "zig")), "the handler was called"
    total = sum(len(v) for k, v in calls.items() if k[2] == "zig")
    assert total >= 20, total
    assert not any(c["admin"] for c in CALLS)
    print(f"actions passed: {len(CASES)} requests answer as v2, {len(REFUSED)} refused by both, "
          f"{len(STRICTER)} refused only by pg-gql, "
          f"{len(DEFERRED)} asynchronous, {total} calls alike")


if __name__ == "__main__":
    main()
