"""pg-gql as an Apollo Federation subgraph beside v2, from v2's own metadata."""

import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
import replay  # noqa: E402

replay.FLAGS["HASURA_GRAPHQL_ENABLE_APOLLO_FEDERATION"] = "true"

SEED = """CREATE TABLE author (id int PRIMARY KEY, name text NOT NULL, secret text);
INSERT INTO author VALUES (1, 'ada', 'x'), (2, 'bel', 'y'), (3, 'cy', 'z');
CREATE TABLE book (id uuid PRIMARY KEY, author_id int NOT NULL REFERENCES author, title text NOT NULL);
INSERT INTO book VALUES ('00000000-0000-0000-0000-00000000000a', 1, 'first'),
                        ('00000000-0000-0000-0000-00000000000b', 2, 'second');
CREATE TABLE line (order_id int, n int, sku text NOT NULL, PRIMARY KEY (order_id, n));
INSERT INTO line VALUES (1, 1, 'p'), (1, 2, 'q');
CREATE TABLE plain (id int PRIMARY KEY);"""


def imported(admin, environment):
    def table(name, configuration=None, entity=True):
        args = {"source": "default", "table": name}
        if configuration:
            args["configuration"] = configuration
        if entity:
            args["apollo_federation_config"] = {"enable": "v1"}
        admin({"type": "pg_track_table", "args": args})

    table("author", {"custom_name": "Writer", "column_config": {"id": {"custom_name": "writerId"}}})
    table("book")
    table("line")
    table("plain", entity=False)
    admin({"type": "pg_create_object_relationship", "args": {
        "source": "default", "table": "book", "name": "writer", "using": {"foreign_key_constraint_on": "author_id"}}})

    def permit(name, role, columns, row=None):
        admin({"type": "pg_create_select_permission", "args": {
            "source": "default", "table": name, "role": role, "permission": {"columns": columns, "filter": row or {}}}})

    permit("author", "user", ["id", "name"], {"id": {"_eq": "x-hasura-user-id"}})
    permit("book", "user", ["id", "author_id", "title"], {"author_id": {"_eq": "x-hasura-user-id"}})
    permit("line", "nokey", ["sku"])
    permit("plain", "outsider", ["id"])

    exported = admin({"type": "export_metadata", "args": {}})
    with tempfile.TemporaryDirectory() as directory:
        source, snapshot, native = (Path(directory) / n for n in ("export.json", "catalog.json", "native.json"))
        source.write_text(json.dumps(exported.get("metadata", exported)))
        for args, env in (([ROOT / "zig-out/bin/pg-gql-server"], dict(environment, PG_GQL_EXPORT_SCHEMA_FILE=str(snapshot))),
                          ([ROOT / "zig-out/bin/pg-gql", "import", source, snapshot, native], None)):
            done = subprocess.run(args, env=env, capture_output=True, text=True, timeout=60)
            assert done.returncode == 0, done.stdout + done.stderr
        return json.loads(native.read_text())


def case(name, query, role=None, variables=None, **session):
    headers = {"x-hasura-" + key.replace("_", "-"): value for key, value in session.items()}
    if role:
        headers["x-hasura-role"] = role
    out = {"name": name, "query": query, "headers": headers}
    if variables is not None:
        out["variables"] = variables
    return out


def reps(*items):
    return {"r": list(items)}


def writer(key):
    return {"__typename": "Writer", "writerId": key}


def book(key):
    return {"__typename": "book", "id": "00000000-0000-0000-0000-00000000000" + key}


def line(order, n):
    return {"__typename": "line", "order_id": order, "n": n}


EVERY = ("query($r: [_Any!]!) { _entities(representations: $r) { __typename ... on Writer { writerId name } "
         "... on book { title writer { name } } ... on line { order_id n sku } } }")
BOOKS = ("query($r: [_Any!]!) { _entities(representations: $r) { ... on Writer { name } "
         "... on book { id title writer { name } } } }")

# The same answer from both.
CASES = [
    case("mixed", EVERY, variables=reps(writer(2), line(1, 2), book("a"), writer(1), writer(9), writer(2))),
    case("own rows", BOOKS, "user", reps(writer(1), writer(2), book("a"), book("b")), user_id="1"),
    case("literal", '{ _entities(representations: [{__typename: "Writer", writerId: 3}]) { ... on Writer { name } } }'),
    case("one, not a list", "query($r: _Any!) { _entities(representations: [$r]) { ... on Writer { name } } }",
         variables={"r": writer(1)}),
    case("aliases beside a table", "query($r: [_Any!]!) { x: _entities(representations: $r) { t: __typename "
         "... on Writer { n: name id: writerId } } plain { id } }", variables=reps(writer(3))),
    case("fragments", "query($r: [_Any!]!) { _entities(representations: $r) { ...w } } fragment w on Writer "
         "{ name ... on Writer { writerId } }", variables=reps(writer(1))),
    case("extra member", EVERY, variables=reps(dict(writer(1), other=5))),
    case("key as text", EVERY, variables=reps(writer("2"))),
    case("null key", EVERY, variables=reps(writer(None), writer(1))),
    case("none", EVERY, variables=reps()),
    case("union", '{ e: __type(name: "_Entity") { kind } a: __type(name: "_Any") { kind } '
         's: __type(name: "_Service") { fields { name type { kind name ofType { name } } } } }'),
]
# Refused or failed by both.
REFUSED = [
    case("hidden column", "query($r: [_Any!]!) { _entities(representations: $r) { ... on Writer { secret } } }",
         "user", reps(writer(1)), user_id="1"),
    case("missing key", EVERY, variables=reps({"__typename": "Writer"})),
    case("half a key", EVERY, variables=reps({"__typename": "line", "order_id": 1})),
    case("no type", EVERY, variables=reps({"writerId": 1})),
    case("not an entity", EVERY, variables=reps({"__typename": "plain", "id": 1})),
    case("key of another kind", EVERY, variables=reps(writer("zzz"))),
    case("no entity at all", '{ _entities(representations: []) { __typename } }', "outsider"),
]
# v2 reads a row by a key the role cannot see, which tells whether it exists.
STRICTER = [case("unread key", "query($r: [_Any!]!) { _entities(representations: $r) { ... on line { sku } } }",
                 "nokey", reps(line(1, 1)))]
SERVICE = [case("sdl " + (role or "admin"), "{ _service { sdl } }", role, user_id="1")
           for role in (None, "user", "nokey")]


def entities(sdl):
    """Each entity type of an SDL: its key and its fields."""
    found = {}
    for name, key, body in re.findall(r'type\s+(\w+)\s*@key\(fields:\s*"([^"]*)"\)\s*\{(.*?)\}', sdl, re.S):
        body = re.sub(r'"(?:\\.|[^"\\])*"', "", body)
        body = re.sub(r"\([^()]*\)", "", body)
        found[name] = (sorted(key.split()), sorted(re.findall(r"(\w+)\s*:", body)))
    return found


def main():
    every = CASES + REFUSED + STRICTER + SERVICE
    observed = replay.run_engines(every, None, SEED, lambda metadata, admin: None, imported)
    failed = []
    for spec in CASES + REFUSED:
        old, new = (observed[spec["name"]][e]["body"] for e in ("hasura", "zig"))
        if spec in CASES:
            agree = old == new and "errors" not in new
        else:
            agree = bool(old.get("errors")) and bool(new.get("errors")) and not old.get("data") and not new.get("data")
        if not agree:
            failed.append(spec["name"])
            print(spec["name"], old, new, sep="\n  ")
    for spec in STRICTER:
        old, new = (observed[spec["name"]][e]["body"] for e in ("hasura", "zig"))
        if not (old.get("data") and new.get("errors") and not new.get("data")):
            failed.append(spec["name"])
            print(spec["name"], old, new, sep="\n  ")
    for spec in SERVICE:
        texts = [observed[spec["name"]][e]["body"]["data"]["_service"]["sdl"] for e in ("hasura", "zig")]
        old, new = map(entities, texts)
        # v2 marks an entity whose key the role cannot read, and omits the key.
        if spec["name"] == "sdl nokey":
            old = {}
        # pg-gql also has the relationships its foreign keys imply.
        same = old.keys() == new.keys() and all(
            old[name][0] == new[name][0] and set(old[name][1]) <= set(new[name][1]) and
            all(extra.startswith(("author", "book_by_")) for extra in set(new[name][1]) - set(old[name][1]))
            for name in old)
        if not same or "_entities" in texts[1] or "_Service" in texts[1]:
            failed.append(spec["name"])
            print(spec["name"], old, new, sep="\n  ")
    assert not failed, failed
    print(f"ok: {len(CASES)} answered and {len(REFUSED)} refused as v2 does, {len(STRICTER)} more strictly, "
          f"{len(SERVICE)} subgraph schemas")


if __name__ == "__main__":
    main()
