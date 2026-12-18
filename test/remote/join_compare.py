"""pg-gql's imported remote relationships beside v2's, against one service.

The service is a second pg-gql behind remote_compare's recording proxy, which
also stands in for a service that fails: an author id of 500, 501 or 502 gets a
broken answer, an error, or no answer in time."""

import json
import subprocess
import sys
import tempfile
import threading
import time
from http.server import ThreadingHTTPServer
from io import BytesIO
from pathlib import Path

import remote_compare as remote
from remote_compare import ROOT, SENT, SERVICE, case, replay

SEED = """CREATE TABLE author (id int PRIMARY KEY, name text NOT NULL);
INSERT INTO author VALUES (1, 'ada'), (2, 'bel');
CREATE TABLE book (id int PRIMARY KEY, author_id int NOT NULL REFERENCES author, title text NOT NULL);
INSERT INTO book VALUES (1, 1, 'x'), (2, 1, 'y'), (3, 2, 'z');
CREATE TABLE todo (id int PRIMARY KEY, author_id int, title text NOT NULL);
INSERT INTO todo VALUES (1, 1, 'ada'), (2, 2, 'b'), (3, 1, 'c'), (4, NULL, 'd'), (5, 9, 'e'),
    (500, 500, 'f'), (501, 501, 'g'), (502, 502, 'h');
CREATE TABLE comment (id int PRIMARY KEY, todo_id int NOT NULL REFERENCES todo);
INSERT INTO comment VALUES (1, 1), (2, 3), (3, 4);"""


class Failing(remote.Proxy):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["content-length"]))
        if b'500' in body:
            return self.say(500, {"oops": 1})
        if b'501' in body:
            return self.say(200, {"data": None, "errors": [{"message": "boom", "extensions": {"code": "X"}}]})
        if b'502' in body:
            time.sleep(3)
            return self.say(200, {"data": {}})
        self.rfile = BytesIO(body)
        super().do_POST()

    def say(self, status, reply):
        data = json.dumps(reply).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        try:
            self.wfile.write(data)
        except BrokenPipeError:
            pass


def by_id(column):
    return {"author_by_pk": {"arguments": {"id": column}}}


# Name to the remote field and the columns it reads.
JOINS = {
    "writer": (by_id("$author_id"), ["author_id"]),
    "capped": (by_id("$author_id"), ["author_id"]),
    "writers": ({"author": {"arguments": {"where": {"id": {"_eq": "$author_id"}}}}}, ["author_id"]),
    "namesake": ({"author": {"arguments": {"where": {"name": {"_eq": "$title"}}}}}, ["title"]),
    "first": ({"author": {"arguments": {"limit": 1, "where": {"id": {"_eq": "$author_id"}}}}}, ["author_id"]),
    "books": ({"author_by_pk": {"arguments": {"id": "$author_id"}, "field": {"book_by_author_id": {"arguments": {}}}}}, ["author_id"]),
}
SDL = """schema { query: query_root }
type query_root { %s }
type author { id: Int! name: String! }"""
ROLES = {
    "user": "author_by_pk(id: Int!): author",
    "preset": 'author_by_pk(id: Int! @preset(value: "x-hasura-user-id")): author',
    "other": "author: [author!]!",
}


def imported(admin, environment, port):
    SERVICE["key"] = environment["PG_GQL_ADMIN_SECRET"]
    with tempfile.TemporaryDirectory() as directory:
        directory = Path(directory)
        service = directory / "service.json"
        service.write_text(json.dumps({"version": 1, "tables": ["author", "book"]}))
        chosen = replay.free_port()
        SERVICE["process"] = subprocess.Popen(
            [ROOT / "zig-out/bin/pg-gql-server"], stderr=subprocess.DEVNULL,
            env=dict(environment, PG_GQL_METADATA_FILE=str(service), PG_GQL_LISTEN_HOST="127.0.0.1",
                     PG_GQL_LISTEN_PORT=chosen))
        SERVICE["url"] = f"http://127.0.0.1:{chosen}/v1/graphql"
        replay.wait(lambda: replay.http_ok(f"http://127.0.0.1:{chosen}/readyz"), "remote service")

        for table in ("todo", "comment"):
            admin({"type": "pg_track_table", "args": {"source": "default", "table": table}})
        admin({"type": "pg_create_object_relationship", "args": {"source": "default", "table": "comment", "name": "todo",
               "using": {"foreign_key_constraint_on": "todo_id"}}})
        admin({"type": "add_remote_schema", "args": {"name": "people", "definition": {
            "url": f"http://host.docker.internal:{port}/hge/people", "timeout_seconds": 1,
            "headers": [{"name": "x-hasura-admin-secret", "value": SERVICE["key"]}],
            "customization": {"root_fields_namespace": "people", "type_names": {"prefix": "P_"}, "field_names": [
                # The `books` join walks through a renamed field.
                {"parent_type": "author", "mapping": {"book_by_author_id": "their_book"}}]}}}})
        for name, (field, columns) in JOINS.items():
            admin({"type": "pg_create_remote_relationship", "args": {"source": "default", "table": "todo", "name": name,
                   "definition": {"to_remote_schema": {"remote_schema": "people", "lhs_fields": columns,
                                                       "remote_field": field}}}})
        for role, root in ROLES.items():
            admin({"type": "add_remote_schema_permissions", "args": {
                "remote_schema": "people", "role": role, "definition": {"schema": SDL % root}}})
            # No role reads `author_id`: the join's key is the operator's.
            admin({"type": "pg_create_select_permission", "args": {
                "source": "default", "table": "todo", "role": role,
                "permission": {"columns": ["id", "title"], "filter": {"id": {"_lt": 4}}}}})

        exported = admin({"type": "export_metadata", "args": {}})
        exported = json.loads(json.dumps(exported).replace(f"host.docker.internal:{port}/hge/",
                                                           f"127.0.0.1:{port}/zig/"))
        source, snapshot, native, sdls = (directory / n for n in ("export.json", "catalog.json", "native.json", "sdl"))
        source.write_text(json.dumps(exported.get("metadata", exported)))
        cli = ROOT / "zig-out/bin/pg-gql"

        def run(*args, **options):
            done = subprocess.run(args, capture_output=True, text=True, timeout=60, **options)
            assert done.returncode == 0, done.stdout + done.stderr

        run(ROOT / "zig-out/bin/pg-gql-server", env=dict(environment, PG_GQL_EXPORT_SCHEMA_FILE=str(snapshot)))
        run(cli, "remote-sdls", source, sdls)
        run(cli, "import", source, snapshot, native, "--remote-sdls", sdls)
        metadata = json.loads(native.read_text())
    # v2 has no cap, so it is set on the import.
    for join in metadata["remote_relationships"]:
        if join["name"] == "capped":
            join["max_keys"] = 1
    SENT.clear()
    return metadata


ALL = 'where: {id: {_lte: 5}}, order_by: {id: asc}'
CASES = [
    case("rows", "{ todo(%s) { id writer { __typename name } title } }" % ALL),
    case("lists", "{ todo(%s) { writers { id name } namesake { id } } }" % ALL),
    case("nested path", "{ todo(where: {id: {_lte: 3}}, order_by: {id: asc}) { books { title id } } }"),
    case("one row", "{ todo_by_pk(id: 3) { w: writer { n: name } writer { id } } }"),
    case("through a relationship", "{ comment(order_by: {id: asc}) { id todo { writer { name } } } }"),
    case("aggregate nodes", "{ todo_aggregate(%s) { aggregate { count } nodes { writer { name } } } }" % ALL),
    case("fragments", "{ todo(%s) { ...f } } fragment f on todo { writer { ...g } } fragment g on P_author { name }" % ALL),
    case("merged arguments", '{ todo_by_pk(id: 1) { writers(where: {name: {_eq: "ada"}}, order_by: {id: desc}) { id } } }'),
    case("fixed argument", "{ todo_by_pk(id: 1) { first(order_by: {id: desc}) { name } } }"),
    case("variable", "query($n: String) { todo_by_pk(id: 1) { writers(where: {name: {_eq: $n}}) { id } } }",
         variables={"n": "ada"}),
    case("unset variable", "query($n: Int) { todo_by_pk(id: 1) { writers(limit: $n) { id } } }"),
    case("same field twice", "{ todo_by_pk(id: 1) { writer { name } writer { id } ...f } todo_by_pk(id: 1) { id } } "
         "fragment f on todo { writer { __typename } }"),
    case("same root twice", "{ todo_by_pk(id: 2) { writer { name } } todo_by_pk(id: 2) { books { id } writer { id } } }"),
    case("join column beside its join", "{ todo_by_pk(id: 1) { author_id writer { name } a: author_id } }"),
    case("two returning", 'mutation { update_todo(where: {id: {_eq: 1}}, _set: {title: "ada"}) '
         "{ a: returning { writer { name } } b: returning { id w: writer { id } } } }"),
    case("join alone", "{ todo(%s) { writer { name } } }" % ALL),
    case("inserted", 'mutation { insert_todo(objects: [{id: 10, author_id: 2, title: "i"}, {id: 11, title: "j"}]) '
         "{ affected_rows returning { writer { name } id } } }"),
    case("inserted one", 'mutation { insert_todo_one(object: {id: 12, author_id: 1, title: "k"}) { writer { name } } }'),
    case("updated", 'mutation { update_todo_by_pk(pk_columns: {id: 12}, _set: {title: "l"}) { title writer { name } } }'),
    case("deleted", "mutation { delete_todo(where: {id: {_gte: 10, _lte: 12}}) { returning { id writer { id } } } }"),
    case("granted, without the column", "{ todo(order_by: {id: asc}) { id writer { name } } }", "user", user_id="2"),
    case("granted, row filter", "{ todo_by_pk(id: 5) { writer { name } } }", "user", user_id="2"),
]
REFUSED = [
    case("no permission on the field", "{ todo { writer { name } } }", "other"),
    case("field the role lacks", "{ todo { writers { id } } }", "user"),
    case("bound argument", "{ todo_by_pk(id: 1) { writer(id: 2) { name } } }"),
    case("join column", "{ todo { author_id } }", "user"),
    case("contradicting arguments", "{ todo_by_pk(id: 1) { writers(where: {id: {_eq: 2}}) { id } } }"),
]
# A key with no row: v2 fails the response where the path goes on past it.
MISSING = case("nested path, no row", "{ todo(where: {id: {_in: [3, 5]}}, order_by: {id: asc}) { books { id } } }")
# v2 puts the join's key over the role's preset, so this role reads every
# author through it. pg-gql gives it no such field.
STRICTER = [case("preset argument", "{ todo { writer { name } } }", "preset", user_id="2")]
# v2 fails the whole response; pg-gql loses the joined field.
FAILING = [case("broken answer", "{ todo_by_pk(id: 500) { id writer { name } } }"),
           case("service error", "{ todo_by_pk(id: 501) { id writer { name } } }"),
           case("too slow", "{ todo_by_pk(id: 502) { id writer { name } } }"),
           case("beside a good join", "{ todo(where: {id: {_in: [1, 500]}}, order_by: {id: asc}) { writer { name } } }")]
COMMITTED = [case("write then failure", 'mutation { update_todo(where: {id: {_eq: 501}}, _set: {title: "written"}) '
                  "{ returning { title writer { name } } } }"),
             case("write is there", "{ todo_by_pk(id: 501) { title } }")]
CAPPED = [case("over the cap", "{ todo(%s) { capped { name } } }" % ALL),
          case("at the cap", "{ todo(where: {id: {_in: [1, 3, 4]}}) { capped { name } } }")]
TYPE = case("type", '{ __type(name: "todo") { fields { name args { name } type { kind name ofType { kind name } } } } }')


def shape(body):
    """The joined fields as published: v2 sorts arguments and keeps `!`."""
    out = {}
    for field in body["data"]["__type"]["fields"]:
        if field["name"] in JOINS:
            kind = field["type"]
            kind = kind["ofType"] if kind["kind"] == "NON_NULL" else kind
            out[field["name"]] = (sorted(a["name"] for a in field["args"]), kind["kind"], kind["name"])
    return out


def main():
    server = ThreadingHTTPServer(("0.0.0.0" if sys.platform == "linux" else "127.0.0.1", 0), Failing)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    port = server.server_address[1]
    every = CASES + REFUSED + STRICTER + FAILING + COMMITTED + CAPPED + [MISSING, TYPE]
    names = iter([spec["name"] for spec in every for _ in (0, 1)])
    queries = {spec["query"] for spec in every}
    marks, post = {}, replay.post

    def recorded(url, body, headers, *args, **options):
        start = len(SENT)
        answered = post(url, body, headers, *args, **options)
        if url.endswith("/v1/graphql") and body.get("query") in queries:
            marks.setdefault(next(names), []).extend(SENT[start:])
        return answered

    replay.post = recorded
    try:
        observed = replay.run_engines(every, None, SEED, lambda metadata, admin: None,
                                      lambda admin, environment: imported(admin, environment, port))
    finally:
        replay.post = post
        server.shutdown()
        if "process" in SERVICE:
            SERVICE["process"].kill()

    failed = []

    def check(spec, holds, *shown):
        if not holds:
            failed.append(spec["name"])
            print(spec["name"], *shown, sep="\n  ")

    def both(spec):
        return (observed[spec["name"]][e]["body"] for e in ("hasura", "zig"))

    def asked(spec, engine):
        """The keys each document to the service asked for."""
        return [sorted(map(json.dumps, body.get("variables", {}).values()))
                for sender, _, _, body in marks.get(spec["name"], []) if sender == engine]

    # A key read to join on never leaves, whatever the shape of the answer.
    for spec in every:
        check(spec, "join:" not in json.dumps(observed[spec["name"]]["zig"]["body"]), "hidden key returned")

    for spec in CASES:
        old, new = both(spec)
        sent = remote.calls(marks.get(spec["name"], []))
        check(spec, old == new and "errors" not in new and sent["hge"] == sent["zig"], old, new, sent)
    for spec in REFUSED:
        old, new = both(spec)
        check(spec, old.get("errors") and new.get("errors") and not old.get("data") and not new.get("data")
              and not asked(spec, "zig"), old, new)
    for spec in STRICTER:
        old, new = both(spec)
        check(spec, "errors" not in old and new.get("errors") and not asked(spec, "zig"), old, new)
    # Three rows want author 1 and 2 and 9, and one none: one document, each once.
    check(CASES[0], [len(k) for k in asked(CASES[0], "zig")] == [3], asked(CASES[0], "zig"))

    for spec in FAILING:
        old, new = both(spec)
        errors = new.get("errors", [])
        row = (new.get("data") or {}).get("todo_by_pk")
        if row is None:
            # One document holds both keys, so a broken one loses both.
            rows = (new.get("data") or {}).get("todo")
            kept = rows == [{"writer": None}, {"writer": None}]
            paths = [["todo", 0, "writer"], ["todo", 1, "writer"]]
        else:
            kept = row == {"id": row["id"], "writer": None}
            paths = [["todo_by_pk", "writer"]]
        check(spec, old.get("errors") and not old.get("data") and kept and [e["path"] for e in errors] == paths
              and all(e["extensions"] == {"code": "remote-schema-error"} for e in errors), old, new)
    check(FAILING[1], next(both(FAILING[1])) and [e["message"] for e in list(both(FAILING[1]))[1]["errors"]] == ["boom"],
          list(both(FAILING[1]))[1])

    old, new = both(COMMITTED[0])
    check(COMMITTED[0], new.get("data") == {"update_todo": {"returning": [{"title": "written", "writer": None}]}}
          and [(e["message"], e["extensions"].get("committed")) for e in new["errors"]]
          == [("boom; the write was committed", True)] and not old.get("data"), old, new)
    old, new = both(COMMITTED[1])
    check(COMMITTED[1], old == new == {"data": {"todo_by_pk": {"title": "written"}}}, old, new)

    old, new = both(CAPPED[0])
    check(CAPPED[0], "errors" not in old and new["data"]["todo"] == [{"capped": None}] * 5
          and len(new["errors"]) == 1 and not asked(CAPPED[0], "zig"), old, new)
    old, new = both(CAPPED[1])
    check(CAPPED[1], old == new and "errors" not in new, old, new)

    old, new = both(MISSING)
    check(MISSING, old.get("errors") and new == {"data": {"todo": [{"books": [{"id": 1}, {"id": 2}]}, {"books": None}]}},
          old, new)

    old, new = (shape(body) for body in both(TYPE))
    check(TYPE, old == new and len(new) == len(JOINS), old, new)
    assert not failed, failed
    print(f"ok: {len(CASES)} answered and {len(REFUSED)} refused as v2 does, {len(STRICTER)} stricter, "
          f"{len(FAILING) + len(COMMITTED) + 1} failures, {len(CAPPED)} fan-out, 1 shape")


if __name__ == "__main__":
    main()
