"""What a caller may not see must not change what they are told. Two databases
hold the same rows as far as a role can see and differ in everything else: other
rows, more or fewer of them, and other values in the columns it is not granted.
The same random queries, drawn from the role's own schema, go to a server over each.
An answer that differs is something learnt of a hidden row. Writes follow: they too
must answer the same, and leave every hidden row as it was.

    zig build && python3 test/permission/hidden_e2e.py [--seed N] [--queries N]
"""
import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
import contextlib
import http.client
import json
import os
from pathlib import Path
import random
import re
import secrets
import subprocess
import sys
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
sys.path.insert(0, str(ROOT / "test/types"))
from extensions_e2e import POSTGIS  # noqa: E402
from replay import bind, docker, free_port, http_ok, port, wait  # noqa: E402

BIN = ROOT / "zig-out/bin/pg-gql-server"

DDL = """
CREATE EXTENSION IF NOT EXISTS postgis;
CREATE EXTENSION pg_trgm;
CREATE TABLE team (id int PRIMARY KEY, name text NOT NULL, open boolean NOT NULL, budget int);
CREATE TABLE person (id int PRIMARY KEY, owner text NOT NULL, public boolean NOT NULL, name text NOT NULL, secret text, score int, team_id int,
  tags text[], about jsonb, spot geometry(Point, 4326), joined timestamptz);
CREATE TABLE note (id int PRIMARY KEY, person_id int NOT NULL, author text NOT NULL, body text NOT NULL, mood text NOT NULL DEFAULT 'calm', price numeric(10, 2), private boolean NOT NULL);
CREATE INDEX ON person USING gist (spot);
CREATE INDEX ON person USING gist (spot);
CREATE INDEX ON note (person_id);
CREATE FUNCTION person_label(p person) RETURNS text LANGUAGE sql STABLE AS $$ SELECT upper(p.name) $$;
CREATE FUNCTION person_remarks(p person) RETURNS SETOF note LANGUAGE sql STABLE AS $$ SELECT * FROM note WHERE person_id = p.id $$;
CREATE FUNCTION find_person(part text) RETURNS SETOF person LANGUAGE sql STABLE AS $$ SELECT * FROM person WHERE name LIKE '%' || part || '%' $$;
"""

ME = {"_eq": {"session": "x-hasura-user-id"}}
OPEN = {"_or": [{"owner": ME}, {"public": {"_eq": True}}]}


def link(source, name, target, kind, one, other):
    return {"source": source, "name": name, "target": target, "kind": kind, "columns": [{"source": one, "target": other}]}


def grant(table, columns, predicate, **more):
    return {"collection": table, "columns": columns, "predicate": predicate, **more}


WRITER = {"insert_columns": ["id", "person_id", "body", "price", "private"], "insert_session_presets": {"author": "x-hasura-user-id"}, "insert_scope": {},
          "update_columns": ["body", "price"], "allow_delete": True}
METADATA = {
    "version": 1, "tables": ["team", "person", "note"], "pages": ["person", "note"], "extensions": [{"name": "pg_trgm", "only": ["person.name", "note.body"]}],
    "global_ids": [{"table": "person", "type": "Person"}],
    "relationships": [link("person", "team", "team", "object", "team_id", "id"), link("team", "people", "person", "array", "id", "team_id"),
                      link("person", "notes", "note", "array", "id", "person_id"), link("note", "person", "person", "object", "person_id", "id")],
    "functions": [{"name": "find_person"}],
    "computed_fields": [{"source": "person", "name": "label", "function": "person_label"}, {"source": "person", "name": "remarks", "function": "person_remarks"}],
    "roles": [
        {"name": "user", "select": [
            grant("team", ["id", "name"], {"open": {"_eq": True}}, relationships=["people"], allow_aggregates=True),
            grant("person", ["id", "name", "label", "score", "team_id", "tags", "about", "spot", "joined"], OPEN, relationships=["team", "notes"], allow_aggregates=True,
                  update_columns=["name", "score", "spot", "tags"]),
            grant("note", ["id", "person_id", "body", "price", "mood"], {"_or": [{"author": ME}, {"private": {"_eq": False}}]}, relationships=["person"], allow_aggregates=True, **WRITER)]},
        # Whose rule looks into other tables, and no aggregates.
        {"name": "near", "select": [
            grant("team", ["id"], {"open": {"_eq": True}}, relationships=["people"]),
            grant("person", ["id", "name", "spot", "about"], {"team": {"open": {"_eq": True}}}, relationships=["team", "notes"], update_columns=["name"]),
            grant("note", ["id", "body"], {"person": {"_or": [{"owner": ME}]}}, relationships=["person"])]},
        # Two that make one: a row either admits, and each cell only where its own does.
        {"name": "names", "select": [grant("person", ["id", "name", "label", "score"], {"public": {"_eq": True}}, relationships=["notes"], allow_aggregates=True),
                                     grant("note", ["id", "person_id", "body", "mood"], {"private": {"_eq": False}}, relationships=["person"], allow_aggregates=True)]},
        # A rule that costs more than a pattern: PostgreSQL would try the pattern first.
        {"name": "places", "select": [grant("person", ["id", "spot", "tags", "about"], {"owner": ME}, relationships=["notes"], allow_aggregates=True),
                                      grant("note", ["id", "price", "mood"], {"_or": [{"author": ME}, {"author": {"_eq": "nobody"}}]}, relationships=["person"], allow_aggregates=True)]}],
    "inherited_roles": [{"name": "both", "roles": ["names", "places"]}],
}

# For each role, which rows it sees and which cells of those; the rest is changed.
TEAM = ("id", "name", "open", "budget")
PERSON = ("id", "owner", "public", "name", "secret", "score", "team_id", "tags", "about", "spot", "joined")
NOTE = ("id", "person_id", "author", "body", "price", "private", "mood")
WORDS = ["river", "harbour", "forest", "meadow", "island", "valley", "Zebra", "apple", "%", "_x", "élan"]
# Each database has a word of its own, only in what is hidden.
ONLY = {"one": "quokka", "other": "jynx"}


def world(role, shared, own):
    """The rows of one database. `shared` draws what the role sees and is the same
    for both; `own` draws what it does not. Rules' columns vary only among values
    that hide or admit the same."""
    teams, people, notes = [], {}, []
    word = lambda r: f"{r.choice(WORDS + getattr(r, 'only', []))} {r.randrange(30)}"  # noqa: E731
    for i in range(1, 9):
        seen, name = shared.random() < 0.6, word(shared)
        if seen:
            teams.append((i, name if role != "near" else word(own), True, own.randrange(1000)))
        elif own.random() < 0.7:
            teams.append((i, word(own), False, own.randrange(1000)))
    opened = {t[0] for t in teams if t[2]}

    def person(r, i):
        return {"id": i, "owner": r.choice(["me", "you", "they"]), "public": r.random() < 0.4, "name": word(r), "secret": word(r), "score": r.choice([None, r.randrange(-20, 20)]),
                "team_id": r.choice([None, *range(1, 10)]), "tags": r.choice([None, r.sample(WORDS, r.randrange(4))]), "about": r.choice([None, {"k": r.randrange(5)}, [1, word(r)]]),
                "spot": r.choice([None, (r.randrange(-20, 20), r.randrange(-20, 20))]), "joined": f"20{r.randrange(10, 26)}-0{r.randrange(1, 10)}-11T00:00:00Z"}

    for i in range(1, 61):
        same, other = person(shared, i), person(own, i)
        mine, public, team = same["owner"] == "me", same["public"], same["team_id"]
        shows = {"user": mine or public, "near": team in opened, "both": mine or public}[role]
        if not shows:
            if own.random() < 0.3:
                continue
            other["owner"], other["public"] = own.choice(["you", "they"]), False
            if role == "near":
                other["owner"], other["public"] = own.choice(["me", "you"]), own.random() < 0.5
                other["team_id"] = own.choice([None] + [n for n in range(1, 10) if n not in opened])
            people[i] = other
            continue
        visible = {"user": set(PERSON) - {"secret", "owner", "public"}, "near": {"id", "name", "spot", "about", "team_id"},
                   "both": {"id"} | ({"name", "score"} if public else set()) | ({"spot", "tags", "about"} if mine else set())}[role]
        for column in PERSON:
            if column not in visible:
                same[column] = other[column]
        # Hidden, and what the rules ask of them stays as it was.
        same["owner"] = "me" if mine else own.choice(["you", "they"])
        same["public"] = public
        if role == "user" and mine:
            same["public"] = own.random() < 0.5
        if role == "near":
            # Notes are seen by who owns the person.
            same["public"] = own.random() < 0.5
        people[i] = same
    # Whose notes `near` reads; of a person it cannot see it reads them as well.
    if role == "near":
        for i in range(1, 61):
            owned = shared.random() < 0.4
            if i in people:
                people[i]["owner"] = "me" if owned else own.choice(["you", "they"])
            elif owned:
                people[i] = dict(person(own, i), owner="me", team_id=None)

    def note(r, i):
        return {"id": i, "person_id": r.randrange(1, 64), "author": r.choice(["me", "you", "they"]), "body": word(r), "mood": word(r), "price": r.choice([None, r.randrange(1, 9999) / 100]), "private": r.random() < 0.5}

    for i in range(1, 161):
        same, other = note(shared, i), note(own, i)
        mine, open_ = same["author"] == "me", not same["private"]
        if role == "near":
            shows = people.get(same["person_id"], {}).get("owner") == "me"
            if shows:
                notes.append(dict(other, id=i, person_id=same["person_id"], body=same["body"]))
            elif own.random() < 0.7:
                notes.append(dict(other, person_id=own.choice([n for n in range(1, 64) if people.get(n, {}).get("owner") != "me"])))
            continue
        if not mine and not open_:
            if own.random() < 0.7:
                notes.append(dict(other, author=own.choice(["you", "they"]), private=True))
            continue
        if role == "user":
            # The rule admits either way, so which one is not shown.
            same["private"] = own.random() < 0.5 if mine else False
        else:
            if not open_:
                same["body"] = other["body"]
            if not mine:
                same["price"] = other["price"]
            # The way to a person is by a column only the first role has.
            same["author"] = "me" if mine else own.choice(["you", "they"])
        if not mine:
            same["author"] = own.choice(["you", "they"])
        notes.append(same)
    return teams, list(people.values()), notes


def literal(value):
    if value is None:
        return "NULL"
    if isinstance(value, bool):
        return str(value).lower()
    if isinstance(value, (int, float)):
        return str(value)
    if isinstance(value, tuple):
        return f"ST_SetSRID(ST_MakePoint({value[0]}, {value[1]}), 4326)"
    if isinstance(value, list) and all(isinstance(v, str) for v in value):
        return "ARRAY[" + ", ".join(literal(v) for v in value) + "]::text[]"
    text = value if isinstance(value, str) else json.dumps(value)
    return "'" + text.replace("'", "''") + "'"


def insert(role, rows):
    teams, people, notes = rows
    out = ["BEGIN; TRUNCATE team, person, note;"]
    for table, columns, values in (("team", TEAM, teams), ("person", PERSON, [[p[c] for c in PERSON] for p in people]), ("note", NOTE, [[n[c] for c in NOTE] for n in notes])):
        for row in values:
            out.append(f"INSERT INTO {table} ({', '.join(columns)}) VALUES ({', '.join(json_or(literal, c, v) for c, v in zip(columns, row))});")
    return "\n".join(out) + "\nCOMMIT; ANALYZE;"


def json_or(plain, column, value):
    return plain(json.dumps(value)) if column == "about" and value is not None else plain(value)


INTROSPECT = """{ __schema { queryType { name } types { kind name
  fields { name args { name type { ...T } } type { ...T } }
  inputFields { name type { ...T } } enumValues { name } } } }
fragment T on __Type { kind name ofType { kind name ofType { kind name ofType { kind name ofType { kind name } } } } }"""


def bare(kind):
    while kind.get("ofType"):
        kind = kind.get("ofType")
    return kind["name"]


def is_list(kind):
    while kind:
        if kind["kind"] == "LIST":
            return True
        kind = kind.get("ofType")
    return False


def required(kind):
    return kind["kind"] == "NON_NULL"


class Asker:
    """Random documents of one role's schema. Every list is put in a total order,
    since PostgreSQL promises none, and the order rows lie in is not a secret."""

    def __init__(self, schema, r, global_ids, but=()):
        self.but = {"node", "nodes", "_service", "_entities", *but}
        self.global_ids = global_ids
        self.types = {t["name"]: t for t in schema["types"]}
        self.query = self.types[schema["queryType"]["name"]]
        self.r = r

    def scalar(self, name):
        r = self.r
        word = r.choice(WORDS)
        made = {"Int": lambda: str(r.randrange(-3, 65)), "Boolean": lambda: r.choice(["true", "false"]), "Float": lambda: r.choice(["0.1", "0.4", "5", "12", "-1"]),
                "numeric": lambda: str(r.randrange(100)), "timestamptz": lambda: f'"20{r.randrange(10, 26)}-05-01T00:00:00Z"', "jsonb": lambda: r.choice(["{k: 1}", "[1]", "2", '"k"']),
                "geometry": lambda: '{type: "Point", coordinates: [%d, %d]}' % (r.randrange(-20, 20), r.randrange(-20, 20)),
                "String": lambda: json.dumps(r.choice([word, word + "%", "%" + word[1:4] + "%", "me", "you", "k", str(r.randrange(20))]), ensure_ascii=False)}
        return made.get(name, made["String"])()

    def value(self, kind, depth):
        if kind["kind"] == "NON_NULL":
            return self.value(kind["ofType"], depth)
        if kind["kind"] == "LIST":
            return "[" + ", ".join(self.value(kind["ofType"], depth) for _ in range(self.r.choice([0, 1, 1, 2, 3]))) + "]"
        found = self.types[kind["name"]]
        if found["kind"] == "ENUM":
            return self.r.choice(found["enumValues"])["name"]
        if found["kind"] == "INPUT_OBJECT":
            return self.object(found, depth)
        return self.scalar(found["name"])

    # Some of these fail on some values and not on others.
    PATHS = ("$.k", "$.k > 2", "$[0] == 1", "strict $.k", "strict $.k == 1", "$.k ? (@ > 3)", "$[*] ? (@ > 0)")

    def given(self, field, depth):
        # Fails on what begins with the word, and on nothing else.
        if "like" in field["name"] and self.r.random() < 0.3:
            return json.dumps(self.r.choice(WORDS)[: self.r.choice([1, 2, 9])] + "\\", ensure_ascii=False)
        if field["name"] == "predicate" and bare(field["type"]).startswith("Int_"):
            return "{%s: %d}" % (self.r.choice(["_eq", "_gt", "_lt", "_gte", "_neq"]), self.r.randrange(6))
        if "jsonb_path" in field["name"]:
            return json.dumps(self.r.choice(self.PATHS))
        return self.value(field["type"], depth)

    def object(self, found, depth):
        fields = found["inputFields"]
        inner = [f for f in fields if self.types[bare(f["type"])]["kind"] == "INPUT_OBJECT"]
        chosen = [f for f in fields if required(f["type"])]
        rest = [f for f in fields if f not in chosen and (depth > 0 or f not in inner)]
        if rest:
            chosen += self.r.sample(rest, min(len(rest), self.r.choice([1, 1, 1, 2])))
        return "{" + ", ".join(f"{f['name']}: {self.given(f, depth - 1)}" for f in chosen) + "}"

    def ordered(self, kind, first=None):
        parts = [f"{{{first}: {self.r.choice(['asc', 'desc'])}}}"] if first else []
        columns = {f["name"] for f in self.types[bare(kind)]["inputFields"]}
        if self.r.random() < 0.6:
            for _ in range(self.r.choice([1, 1, 2])):
                parts.append(self.object({"inputFields": [self.r.choice(self.types[bare(kind)]["inputFields"])]}, 2))
        assert "id" in columns
        return "[" + ", ".join([*parts, "{id: asc}"]) + "]"

    def arguments(self, field, depth):
        given = {a["name"]: a["type"] for a in field["args"]}
        out, first, r = [], None, self.r
        page = "after" in given and "order_by" in given and "limit" not in given
        if page:
            return [f"{r.choice(['first', 'last'])}: {r.randrange(1, 12)}"] + ([f"where: {self.value(given['where'], 2)}"] if r.random() < 0.5 else [])
        for name, kind in given.items():
            if name in ("order_by", "after", "before", "first", "last"):
                continue
            if name in ("limit", "offset"):
                if r.random() < 0.3:
                    out.append(f"{name}: {r.randrange(0, 9)}")
            elif name == "distinct_on":
                if r.random() < 0.15:
                    first = r.choice([v for v in self.types[bare(kind)]["enumValues"] if v["name"] not in ("about", "spot", "label")])["name"]
                    out.append(f"distinct_on: {first}")
            elif name in ("digits", "simplify", "globalId"):
                if required(kind) or r.random() < 0.3:
                    out.append(f"{name}: " + {"digits": str(r.randrange(16)), "simplify": "0.5", "globalId": json.dumps(r.choice(self.global_ids))}[name])
            elif name == "columns":
                if r.random() < 0.5:
                    out.append("columns: [" + r.choice(self.types[bare(kind)]["enumValues"])["name"] + "]")
            elif required(kind) or r.random() < (0.6 if name == "where" else 0.3):
                out.append(f"{name}: {self.value(kind, depth)}")
        if "order_by" in given:
            out.append("order_by: " + self.ordered(given["order_by"], first))
        return out

    def selection(self, name, depth):
        found, out = self.types[name], []
        if found["kind"] == "UNION" or not found["fields"]:
            return "{ __typename }"
        plain = [f for f in found["fields"] if self.types[bare(f["type"])]["kind"] in ("SCALAR", "ENUM")]
        deep = [f for f in found["fields"] if f not in plain]
        chosen = self.r.sample(plain, min(len(plain), self.r.randrange(1, 5))) if plain else []
        if deep and (depth > 0 or not plain):
            chosen += self.r.sample(deep, min(len(deep), self.r.choice([1, 1, 2])))
        for index, field in enumerate(chosen):
            out.append(self.field(field, depth - 1, f"f{index}"))
        return "{ " + " ".join(out) + " }"

    def field(self, field, depth, alias):
        arguments = self.arguments(field, 2)
        text = f"{alias}: {field['name']}" + (f"({', '.join(arguments)})" if arguments else "")
        name = bare(field["type"])
        if self.types[name]["kind"] not in ("SCALAR", "ENUM"):
            text += " " + self.selection(name, depth)
        return text

    def document(self):
        roots = [f for f in self.query["fields"] if f["name"] not in self.but]
        return "{ " + self.field(self.r.choice(roots), 3, "a") + " }"

    def mutation(self, mutations):
        r = self.r
        where = lambda table: self.value({"kind": "INPUT_OBJECT", "name": f"{table}_bool_exp", "ofType": None}, 2)  # noqa: E731
        kind = r.choice(mutations)
        if kind == "update_person":
            change = r.choice(["_set: {name: %s}" % self.scalar("String"), "_inc: {score: 1}", "_set: {spot: %s}" % self.scalar("geometry")])
            return "mutation { update_person(where: %s, %s) { affected_rows } }" % (where("person"), change)
        if kind == "update_note":
            return "mutation { update_note(where: %s, _set: {body: %s}) { affected_rows } }" % (where("note"), self.scalar("String"))
        if kind == "delete_note":
            return "mutation { delete_note(where: {_and: [{id: {_gt: %d}}, %s]}) { affected_rows } }" % (r.randrange(120), where("note"))
        return "mutation { insert_note_one(object: {id: %d, person_id: %d, body: %s, private: %s}) { id body person { name label notes_aggregate { aggregate { count } } } } }" % (
            r.randrange(1000, 10**8), r.randrange(1, 64), self.scalar("String"), self.scalar("Boolean"))


def position(cursor):
    """What a cursor tells, but for when it was made."""
    text = cursor[1]
    told = json.loads(base64.urlsafe_b64decode(text + "=" * (-len(text) % 4)))
    del told["e"]
    return base64.b64encode(json.dumps(told).encode()).decode()


def main():
    options = argparse.ArgumentParser()
    options.add_argument("--seed", type=int, default=1)
    options.add_argument("--queries", type=int, default=1500)
    options = options.parse_args()
    password, admin = secrets.token_hex(24), secrets.token_hex(32)
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        container = docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + password, POSTGIS)
        scope.callback(docker, "rm", "-f", "-v", container)
        wait(lambda: subprocess.run(["docker", "exec", container, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0, "PostgreSQL")

        def psql(database, sql):
            done = subprocess.run(["docker", "exec", "-i", container, "psql", "-qtA", "-v", "ON_ERROR_STOP=1", "-h", "127.0.0.1", "-U", "pggql", "-d", database],
                                  input=sql, capture_output=True, text=True, timeout=120)
            assert done.returncode == 0, (sql[:300], done.stderr)
            return done.stdout.strip()

        metadata = Path(directory) / "metadata.json"
        metadata.write_text(json.dumps(METADATA))
        servers, indexed = [], []
        for name in ("one", "other"):
            psql("pggql", f"CREATE DATABASE {name}")
            psql(name, DDL)
            bind(name, "127.0.0.1", port(container, 5432), "pggql", password)
            # The second pair reads by index where it can, which a small table otherwise is not.
            for pair, planner in ((servers, ""), (indexed, "-c enable_seqscan=off -c enable_sort=off")):
                listen, log = free_port(), Path(directory) / f"{name}-{len(planner)}.log"
                with log.open("w") as sink:
                    process = subprocess.Popen([str(BIN)], stdout=sink, stderr=sink, env={
                        "PGOPTIONS": planner,
                        "PATH": os.environ["PATH"], "PG_GQL_DB_HOST": "127.0.0.1", "PG_GQL_DB_PORT": port(container, 5432), "PG_GQL_DB_USER": "pggql", "PG_GQL_DB_NAME": name,
                        "PG_GQL_DB_PASSWORD": password, "PG_GQL_LISTEN_HOST": "127.0.0.1", "PG_GQL_LISTEN_PORT": listen, "PG_GQL_ADMIN_SECRET": admin,
                        "PG_GQL_CURSOR_KEYS": "k" * 40, "PG_GQL_POOL_SIZE": "4", "PG_GQL_METADATA_FILE": str(metadata)})
                scope.callback(process.wait, timeout=10)
                scope.callback(process.terminate)
                wait(lambda: process.poll() is not None or http_ok(f"http://127.0.0.1:{listen}/readyz"), "server")
                assert process.poll() is None, log.read_text()
                pair.append((name, listen))

        # A connection for each of so many requests would use up the machine's ports.
        kept = threading.local()

        def ask(listen, query, role):
            headers = {"Content-Type": "application/json", "x-hasura-admin-secret": admin} | ({"x-hasura-role": role, "x-hasura-user-id": "me"} if role else {})
            for last in (False, True):
                connection = kept.__dict__.setdefault(listen, http.client.HTTPConnection("127.0.0.1", int(listen), timeout=60))
                try:
                    connection.request("POST", "/v1/graphql", json.dumps({"query": query}), headers)
                    return json.loads(connection.getresponse().read())
                except (http.client.RemoteDisconnected, ConnectionError):
                    # Closed by the server while it was idle.
                    connection.close()
                    if last:
                        raise

        def everywhere(query, role, servers=servers):
            return [json.loads(re.sub(r"v1\.([\w-]+)\.[\w-]+", position, json.dumps(ask(listen, query, role)))) for _, listen in servers]

        with ThreadPoolExecutor(6) as pool:
            for role in ("user", "near", "both"):
                r = random.Random(f"{options.seed} {role}")
                for name, _ in servers:
                    own = random.Random(f"{options.seed} {role} {name}")
                    own.only = [ONLY[name]] * 5
                    psql(name, insert(role, world(role, random.Random(f"{options.seed} {role}"), own)))
                schema = everywhere(INTROSPECT, role)
                assert schema[0] == schema[1]
                # One row at a time, beside something PostgreSQL fails on: if it tries that
                # before the rule, failing or not says whether a hidden row is there.
                far = '{type: "Point", crs: {type: "name", properties: {name: "urn:ogc:def:crs:EPSG::3857"}}, coordinates: [1, 1]}'
                probes = {"person": ['name: {_regex: "("}', 'name: {_similar: "("}', "name: {_like: \"é\\\\\"}", 'about: {_jsonb_path_match: "$.k"}', 'about: {_jsonb_path_exists: "strict $.k"}',
                                     "spot: {_st_intersects: %s}" % far, "spot: {_st_d_within: {distance: -1, from: {type: \"Point\", coordinates: [1, 1]}}}",
                                     "spot_distance: {to: %s, _gte: 0}" % far, "spot_distance: {to: {type: \"Point\", coordinates: [1, 1]}, _lte: -1}"],
                          "note": ['body: {_iregex: "["}']}
                documents = ["{ %s(where: {id: {_eq: %d}, _and: {%s}}) { id } }" % (table, i, probe) for table, tried in probes.items() for probe in tried for i in range(1, 61)]
                if role == "near":
                    documents += ["mutation { update_person(where: {id: {_eq: %d}, _and: {%s}}, _set: {name: \"same\"}) { affected_rows } }" % (i, probe) for probe in probes["person"] for i in range(1, 61)]
                # And without a row at all: planning tries a pattern on what it has sampled of a column.
                pairs = sorted({word[i:i + 2] for word in [*WORDS, *ONLY.values()] for i in range(len(word) - 1) if len(word) > 2})
                documents += ["{ %s(where: {%s: {_like: %s}}) { id } }" % (table, column, json.dumps("%" + pair + "\\", ensure_ascii=False))
                              for table, column in (("person", "name"), ("note", "body"), *([("note", "mood")] if role != "near" else [])) for pair in pairs]

                # Sorting by distance reads the index first, and the rule only then.
                area = "%s(where: {spot: {_st_d_within: {distance: 3, from: {type: \"Point\", coordinates: [%d, %d]}}}}, order_by: {spot_distance: {to: %s}}, limit: 1) { id }"
                documents += ["{ " + area % ("person", x, y, far) + " }" for x in range(-18, 20, 6) for y in range(-18, 20, 6)]

                def tells(asked):
                    """Which rows PostgreSQL tries first can change with its plan, so one that is
                    shown may fail the one time and not the other. A hidden one makes a lasting difference."""
                    document, pair = asked
                    one, other = everywhere(document, role, pair)
                    if one == other:
                        return None
                    again = [everywhere(document, role, pair) for _ in range(15)]
                    seen = [{json.dumps(answer[i]) for answer in [(one, other), *again]} for i in (0, 1)]
                    return (document, one, other) if not seen[0] & seen[1] else None

                told = [(found[0], found[1:]) for found in pool.map(tells, [(d, pair) for pair in (servers, indexed) for d in documents]) if found]
                if os.environ.get("SHOW"):
                    print(role, len(told), "of", len(documents), "tell;", sorted({re.sub(r"\d+}, _and", "N}, _and", d) for d, _ in told}))
                else:
                    assert not told, f"{role}: failing tells of a hidden row\n{told[0]}"
                asker = Asker(schema[0]["data"]["__schema"], r, [row["globalId"] for row in everywhere("{ person { globalId } }", None)[0]["data"]["person"]],
                              # Its own SQL looks at names, whichever of them the row shows: what an application writes is trusted.
                              ("find_person", "find_person_aggregate") if role == "both" else ())
                documents = [asker.document() for _ in range(options.queries)]
                answers = list(pool.map(lambda d: everywhere(d, role), documents))
                told = 0
                for document, (one, other) in zip(documents, answers):
                    assert one == other, f"{role}, seed {options.seed}: what is hidden changes the answer\n{document}\n{json.dumps(one)[:1500]}\n{json.dumps(other)[:1500]}"
                    told += "errors" not in one and any(part not in ("[]", "null", "0") for part in [json.dumps(v) for v in one["data"].values()])
                failed = [(d, a) for d, (a, _) in zip(documents, answers) if "errors" in a]
                # The worlds do differ, and the questions do reach what differs.
                apart = sum(one != other for one, other in pool.map(lambda d: everywhere(d, None), documents[:300]))
                print(f"{role}: {len(documents)} queries, {told} told something, {len(failed)} failed alike; {apart} of 300 differ for an administrator", flush=True)
                if os.environ.get("SHOW"):
                    for document, answer in sorted(failed, key=lambda f: len(f[0]))[:10]:
                        print("  ", document[:400], json.dumps(answer["errors"])[:200])
                assert told > len(documents) // 3 and len(failed) < len(documents) // 4 and apart > 60, "too little was asked to tell"

                mutations = {"user": ["update_person", "update_note", "delete_note", "insert_note"]}.get(role)
                if not mutations:
                    continue
                hidden = "SELECT md5(coalesce(string_agg(t::text, '|' ORDER BY t::text), '')) FROM (%s) t"
                hidden = [hidden % "SELECT * FROM person WHERE owner <> 'me' AND NOT public", hidden % "SELECT * FROM note WHERE author <> 'me' AND private",
                          hidden % "SELECT id, secret, owner, public, team_id FROM person", hidden % "SELECT * FROM team"]
                before = [[psql(name, q) for q in hidden] for name, _ in servers]
                wrote = 0
                for _ in range(options.queries // 5):
                    document = asker.mutation(mutations)
                    one, other = everywhere(document, role)
                    assert one == other, f"{role}, seed {options.seed}: a write tells of what is hidden\n{document}\n{one}\n{other}"
                    wrote += "errors" not in one and '"affected_rows": 0' not in json.dumps(one)
                assert [[psql(name, q) for q in hidden] for name, _ in servers] == before, "a write reached a hidden row"
                assert wrote > options.queries // 25, wrote
                print(f"{role}: {options.queries // 5} writes, {wrote} did something, none to a hidden row", flush=True)
    print("nothing hidden changes an answer")


if __name__ == "__main__":
    main()
