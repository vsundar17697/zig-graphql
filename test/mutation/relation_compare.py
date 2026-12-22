"""Relationships from an action's output to tables (G5.01): the ones v2 holds,
imported, give its answers under the same permissions.

    zig build && python3 test/mutation/relation_compare.py
"""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import sys
import threading

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test/replay", "test/query", "test/mutation"):
    sys.path.insert(0, str(ROOT / directory))
import replay  # noqa: E402
from action_compare import imported, who  # noqa: E402
from query_compare import same  # noqa: E402

# A renamed table and renamed columns: the mapping names the database's.
SEED = """
CREATE TABLE person (id int PRIMARY KEY, name text, secret text);
CREATE TABLE pet (id int PRIMARY KEY, owner int REFERENCES person, name text);
INSERT INTO person VALUES (1,'a','s1'),(2,'b','s2');
INSERT INTO pet VALUES (1,1,'x'),(2,1,'y'),(3,2,'w'),(4,1,'z');
"""


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        self.rfile.read(int(self.headers.get("content-length") or 0))
        one = {"note": "n", "owner_id": 1, "other": 7}
        answers = {"one": one, "nothing": {"note": "q"}, "none": None,
                   "many": [one, {"note": "m", "owner_id": 2, "other": 8}, {"note": "z", "owner_id": None, "other": 1},
                            {"note": "gone", "owner_id": 99, "other": 1}, {"note": "again", "owner_id": 1}]}
        data = json.dumps(answers[self.path.rsplit("/", 1)[1]]).encode()
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


ROLES = ("user", "petless", "guest")
RETURNS = {"one": "Out", "many": "[Out!]!", "nothing": "Out", "none": "Out"}
FULL = "{ note owner_id owner { id full animals { called } } animals(order_by: {id: desc}) { id called } }"
QUERIES = {
    "one": "{ one %s }" % FULL,
    "many": "{ many %s }" % FULL,
    "keys unselected": "{ many { owner { full } } }",
    "arguments": '{ many { animals(where: {called: {_neq: "y"}}, order_by: {called: desc}, limit: 1, offset: 1) { called } } }',
    "variables": "query($c: String!, $n: Int) { one { animals(where: {called: {_eq: $c}}, limit: $n) { id } } }",
    "distinct": "{ one { animals(distinct_on: owner, order_by: [{owner: asc}, {id: desc}]) { id } } }",
    "aliases": "{ first: one { a: animals(limit: 1, order_by: {id: asc}) { id } b: animals(order_by: {id: desc}) { id } "
               "__typename } second: one { boss: owner { __typename full } } }",
    "fragments": "query { one { ...f } } fragment f on Out { owner { ...p } note } fragment p on person { full }",
    "predicate on owner": '{ many { owner { animals(where: {keeper: {full: {_eq: "a"}}}) { id } } } }',
    "aggregate": "{ many { animals_aggregate { aggregate { count } nodes { id } } } }",
    "hidden": "{ one { owner { secret } } }",
    "none": "{ none %s }" % FULL,
}
CASES = [dict(name=f"{name} as {role or 'operator'}", query=query, headers=who(role) if role else {},
              **({"variables": {"c": "x", "n": 5}} if name == "variables" else {}))
         for name, query in QUERIES.items() for role in (None,) + ROLES]
TYPE = '{ t: __type(name: "Out") { fields { name args { name type { kind name ofType { kind name } } } ' \
       "type { kind name ofType { kind name ofType { kind name ofType { name } } } } } } }"
CASES += [dict(name=f"shape as {role or 'operator'}", query=TYPE, headers=who(role) if role else {}) for role in (None,) + ROLES]
CASES += [dict(name="null key", query="{ nothing %s }" % FULL, headers={}),
          dict(name="later", query="LATER", headers=who("user"))]


def later(send, url, headers):
    ident = send(url, {"query": "mutation { later }"}, headers)["body"]["data"]["later"]
    ask = {"query": '{ later(id: "%s") { output %s errors } }' % (ident, FULL)}
    for _ in range(150):
        answer = send(url, ask, headers)
        found = (answer["body"].get("data") or {}).get("later")
        # While pending, v2 answers an output of nulls once the type has relationships.
        if found is None or (found["output"] or {}).get("note") or found["errors"] is not None:
            return answer
        threading.Event().wait(0.2)
    raise AssertionError(answer)


def shape(body):
    """The type's fields, whatever order each engine lists them in."""
    by_name = lambda entry: entry["name"]
    return sorted((dict(field, args=sorted(field["args"], key=by_name)) for field in body["data"]["t"]["fields"]), key=by_name)


def typed(v2, ours):
    """v2's answer, with the null it gives where its own type says a list or a
    result made the empty one, and how many there were."""
    if isinstance(v2, dict) and isinstance(ours, dict):
        out, count = {}, 0
        for key, value in v2.items():
            empty = {"animals": [], "animals_aggregate": {"aggregate": {"count": 0}, "nodes": []}}.get(key)
            if value is None and empty is not None and ours.get(key) == empty:
                out[key], more = empty, 1
            else:
                out[key], more = typed(value, ours.get(key))
            count += more
        return out, count
    if isinstance(v2, list) and isinstance(ours, list) and len(v2) == len(ours):
        found = [typed(a, b) for a, b in zip(v2, ours)]
        return [a for a, _ in found], sum(n for _, n in found)
    return v2, 0


def main():
    server = ThreadingHTTPServer(("0.0.0.0" if sys.platform == "linux" else "127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    handler_port = server.server_address[1]

    def configure(_, admin):
        def call(kind, **args):
            admin({"type": kind, "args": args})

        call("pg_track_table", source="default", table="person",
             configuration={"column_config": {"name": {"custom_name": "full"}}})
        call("pg_track_table", source="default", table="pet",
             configuration={"custom_name": "animal", "column_config": {"name": {"custom_name": "called"}}})
        call("pg_create_array_relationship", source="default", table="person", name="animals",
             using={"foreign_key_constraint_on": {"table": "pet", "column": "owner"}})
        call("pg_create_object_relationship", source="default", table="pet", name="keeper",
             using={"foreign_key_constraint_on": "owner"})
        own = {"id": {"_eq": "X-Hasura-User-Id"}}
        for table, role, permission in (
            ("person", "user", {"columns": ["id", "name"], "filter": own, "allow_aggregations": True}),
            # The join reads `owner`, which this role cannot.
            ("pet", "user", {"columns": ["id", "name"], "filter": {}, "limit": 2}),
            ("pet", "petless", {"columns": ["id"], "filter": {}, "allow_aggregations": True}),
        ):
            call("pg_create_select_permission", source="default", table=table, role=role, permission=permission)
        call("set_custom_types", objects=[{
            "name": "Out", "fields": [{"name": "note", "type": "String"}, {"name": "owner_id", "type": "Int"},
                                      {"name": "other", "type": "Int"}],
            "relationships": [
                {"name": "owner", "type": "object", "remote_table": "person", "source": "default",
                 "field_mapping": {"owner_id": "id"}},
                {"name": "animals", "type": "array", "remote_table": {"schema": "public", "name": "pet"},
                 "source": "default", "field_mapping": {"owner_id": "owner"}}]}])
        base = f"http://host.docker.internal:{handler_port}/hasura"
        for name, output in RETURNS.items():
            call("create_action", name=name, definition={
                "kind": "synchronous", "type": "query", "arguments": [], "output_type": output, "handler": f"{base}/{name}"})
            for role in ROLES:
                call("create_action_permission", action=name, role=role)
        call("create_action", name="later", definition={
            "kind": "asynchronous", "type": "mutation", "arguments": [], "output_type": "Out", "handler": f"{base}/one"})
        call("create_action_permission", action="later", role="user")

    def prepare(admin, environment):
        return imported(admin, environment, handler_port)

    original = replay.post

    def post(url, sent, headers):
        return later(original, url, headers) if sent.get("query") == "LATER" else original(url, sent, headers)

    # The caller's own row is person 1.
    for spec in CASES:
        if spec["headers"]:
            spec["headers"] = dict(spec["headers"], **{"x-hasura-user-id": "1"})  # not who()'s
    replay.post = post
    try:
        observed = replay.run_engines(CASES, None, SEED, configure, prepare)
    finally:
        replay.post = original
        server.shutdown()

    failed, refused, lists = [], 0, 0
    for spec in CASES:
        name = spec["name"]
        old, new = (observed[name][engine]["body"] for engine in ("hasura", "zig"))
        if name.startswith("shape"):
            agree = shape(old) == shape(new)
        elif "errors" in old:
            agree = "errors" in new and new.get("data") is None
            refused += 1
        else:
            old, found = typed(old, new)
            lists += found
            agree = same(old, new)
        if not agree:
            failed.append(name)
            print("CASE", name, json.dumps(old), json.dumps(new), sep="\n  ")
    assert not failed, failed
    assert lists, "the null key case is gone"
    print(f"action relationships passed: {len(CASES) - refused} answers as v2, {refused} refused by both, "
          f"{lists} empty lists where v2 answers null for a non-null field")


if __name__ == "__main__":
    main()
