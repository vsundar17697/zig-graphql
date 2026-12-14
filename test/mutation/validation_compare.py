"""Input validation webhooks (G3.07): v2 and pg-gql make the same calls, give the
same answers and write the same rows.

    zig build && python3 test/mutation/validation_compare.py
"""
import contextlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import sys
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test/replay", "test/query"):
    sys.path.insert(0, str(ROOT / directory))
import replay  # noqa: E402
from query_compare import same  # noqa: E402

SEED = """
CREATE TABLE list (id serial PRIMARY KEY, name text);
CREATE TABLE item (id serial PRIMARY KEY, title text, n int DEFAULT 0, owner text, list_id int REFERENCES list);
"""
CALLS = []


class Hook(BaseHTTPRequestHandler):
    """One path per behaviour. The engine is named by the last path part."""

    def log_message(self, *args):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        _, behaviour, engine = self.path.split("/")
        CALLS.append({"engine": engine, "behaviour": behaviour, "body": body,
                      "static": self.headers.get("x-static"), "secret": self.headers.get("x-secret"),
                      "custom": self.headers.get("x-custom"), "admin": self.headers.get("x-hasura-admin-secret")})
        if behaviour == "slow":
            time.sleep(3)
        status, answer = {"refuse": (400, {"message": "title is taken"}), "broken": (500, {"oops": 1}),
                          "plain": (400, "nope")}.get(behaviour, (200, {}))
        data = json.dumps(answer).encode()
        with contextlib.suppress(OSError):
            self.send_response(status)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)


ROLES = {  # role: behaviour, extra definition
    "user": ("ok", {}),
    "forwarding": ("ok", {"forward_client_headers": True, "headers": [{"name": "x-static", "value": "s"},
                                                                     {"name": "x-secret", "value_from_env": "HOOK_SECRET"}]}),
    "refused": ("refuse", {}),
    "broken": ("broken", {}),
    "plain": ("plain", {}),
    "slow": ("slow", {"timeout": 1}),
}


def who(role):
    return {"x-hasura-role": role, "x-hasura-user": "u1", "x-custom": "c"}


def case(name, query, role="user", **variables):
    return dict(name=name, query=query, headers=who(role), **({"variables": variables} if variables else {}))


CASES = [
    case("insert many", 'mutation { insert_item(objects: [{title: "a"}, {title: "b", n: 2}]) { affected_rows } }'),
    case("insert one", 'mutation { insert_item_one(object: {title: "c"}) { title owner } }'),
    case("insert variables", "mutation($o: item_insert_input!) { insert_item_one(object: $o) { title } }", o={"title": "v"}),
    case("nested array", 'mutation { insert_list_one(object: {name: "l", items: {data: [{title: "n1"}, {title: "n2"}]}}) { name } }'),
    case("nested in two rows", 'mutation { insert_list(objects: [{name: "p", items: {data: [{title: "p1"}]}}, {name: "q", items: {data: [{title: "q1"}]}}]) { affected_rows } }'),
    case("nested object", 'mutation { insert_item_one(object: {title: "n3", list: {data: {name: "l2"}}}) { title } }'),
    case("upsert", 'mutation { insert_item_one(object: {id: 1, title: "u"}, on_conflict: {constraint: item_pkey, update_columns: [title]}) { title } }'),
    case("empty insert", "mutation { insert_item(objects: []) { affected_rows } }"),
    case("update", 'mutation { update_item(where: {id: {_eq: 1}}, _set: {title: "x"}, _inc: {n: 1}) { affected_rows } }'),
    case("update by pk", 'mutation { update_item_by_pk(pk_columns: {id: 1}, _set: {title: "y"}) { title } }'),
    case("update many", 'mutation { update_item_many(updates: [{where: {id: {_eq: 1}}, _set: {n: 3}}, {where: {id: {_eq: 2}}, _set: {n: 4}}]) { affected_rows } }'),
    case("delete", "mutation { delete_item(where: {id: {_eq: 100}}) { affected_rows } }"),
    case("delete by pk", "mutation { delete_item_by_pk(id: 101) { id } }"),
    case("two roots", 'mutation { a: insert_item_one(object: {title: "r1"}) { title } b: insert_item_one(object: {title: "r2"}) { title } }'),
    case("forwarding", 'mutation { insert_item_one(object: {title: "f"}) { title } }', "forwarding"),
    case("refused", 'mutation { insert_item_one(object: {title: "no"}) { title } }', "refused"),
    case("refused first of two", 'mutation { a: insert_item_one(object: {title: "no"}) { title } b: delete_item(where: {}) { affected_rows } }', "refused"),
    case("refused update", 'mutation { update_item(where: {}, _set: {title: "no"}) { affected_rows } }', "refused"),
    case("refused delete", "mutation { delete_item(where: {}) { affected_rows } }", "refused"),
    case("refused nested child", 'mutation { insert_list_one(object: {name: "x", items: {data: [{title: "no"}]}}) { name } }', "refused"),
    case("broken", 'mutation { insert_item_one(object: {title: "no"}) { title } }', "broken"),
    case("plain", 'mutation { insert_item_one(object: {title: "no"}) { title } }', "plain"),
    case("slow", 'mutation { insert_item_one(object: {title: "no"}) { title } }', "slow"),
    case("admin", 'mutation { insert_item_one(object: {title: "adm"}) { title } }', "admin"),
    dict(name="rows", query="{ item(order_by: {id: asc}) { title n owner } list(order_by: {id: asc}) { name } }"),
]


def main():
    # Docker Desktop reaches loopback; on Linux v2 arrives at the gateway address.
    server = ThreadingHTTPServer(("0.0.0.0" if sys.platform == "linux" else "127.0.0.1", 0), Hook)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    hook_port = server.server_address[1]
    os.environ["HOOK_SECRET"] = "from-the-environment"

    def configure(_, admin):
        def call(kind, **args):
            admin({"type": kind, "args": dict(source="default", **args)})

        call("pg_track_table", table="item")
        call("pg_track_table", table="list")
        call("pg_create_array_relationship", table="list", name="items", using={"foreign_key_constraint_on": {"table": "item", "column": "list_id"}})
        call("pg_create_object_relationship", table="item", name="list", using={"foreign_key_constraint_on": "list_id"})
        for role, (behaviour, extra) in ROLES.items():
            # v2 runs in a container, pg-gql beside this script.
            definition = dict(extra, url=f"http://host.docker.internal:{hook_port}/{behaviour}/hasura")
            definition["headers"] = [dict(h) if "value" in h else {"name": h["name"], "value": "from-the-environment"}
                                     for h in extra.get("headers", [])]
            validate = {"type": "http", "definition": definition}
            for table, columns in (("item", ["id", "title", "n", "list_id"]), ("list", ["id", "name"])):
                call("pg_create_select_permission", table=table, role=role, permission={"columns": "*", "filter": {}})
                insert = {"columns": columns, "check": {}, "validate_input": validate}
                if table == "item":
                    insert["set"] = {"owner": "x-hasura-user"}
                call("pg_create_insert_permission", table=table, role=role, permission=insert)
                call("pg_create_update_permission", table=table, role=role, permission={"columns": columns, "filter": {}, "validate_input": validate})
                call("pg_create_delete_permission", table=table, role=role, permission={"filter": {}, "validate_input": validate})

    def prepare(admin, environment):
        roles = []
        for role, (behaviour, extra) in ROLES.items():
            validation = {"url": f"http://127.0.0.1:{hook_port}/{behaviour}/zig", "forward_client_headers": extra.get("forward_client_headers", False),
                          "headers": extra.get("headers", []), "timeout_seconds": extra.get("timeout", 10)}
            grants = []
            for table, columns, relationships, written in (
                    ("item", ["id", "title", "n", "owner", "list_id"], ["list"], ["id", "title", "n", "list_id"]),
                    ("list", ["id", "name"], ["items"], ["id", "name"])):
                grant = {"collection": table, "columns": columns, "relationships": relationships, "predicate": {},
                         "insert_columns": written, "update_columns": written, "allow_delete": True,
                         "insert_validation": validation, "update_validation": validation, "delete_validation": validation}
                if table == "item":
                    grant["insert_session_presets"] = {"owner": "x-hasura-user"}
                grants.append(grant)
            roles.append({"name": role, "select": grants})
        return {"version": 1, "tables": ["item", "list"], "roles": roles, "relationships": [
            {"source": "list", "name": "items", "target": "item", "kind": "array", "columns": [{"source": "id", "target": "list_id"}]}]}

    calls = {}
    # One run of both engines, noting which calls each case caused.
    original = replay.post

    def post(url, body, headers):
        start = len(CALLS)
        answer = original(url, body, headers)
        for found in CALLS[start:]:
            calls.setdefault((body["query"], headers.get("x-hasura-role"), found["engine"]), []).append(found)
        return answer

    replay.post = post
    try:
        observed = replay.run_engines(CASES, None, SEED, configure, prepare)
    finally:
        replay.post = original
        server.shutdown()

    failed = []
    for spec in CASES:
        result = observed[spec["name"]]
        key = (spec["query"], spec.get("headers", {}).get("x-hasura-role"))
        made = {engine: [{k: v for k, v in c.items() if k != "engine"} for c in calls.get((*key, engine), [])]
                for engine in ("hasura", "zig")}
        if not same(result["hasura"]["body"], result["zig"]["body"]) or made["hasura"] != made["zig"]:
            failed.append(spec["name"])
            print(spec["name"], result["hasura"]["body"], result["zig"]["body"], made["hasura"], made["zig"], sep="\n  ")
    assert not failed, failed
    total = sum(len(v) for k, v in calls.items() if k[2] == "zig")
    assert total >= 20, total
    # The callers here send the admin secret; no hook ever sees it.
    assert not any(c["admin"] for c in CALLS)
    print(f"validation passed: {len(CASES)} requests and {total} calls match v2")


if __name__ == "__main__":
    main()
