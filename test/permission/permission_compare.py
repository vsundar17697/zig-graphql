"""Import v2's permissions and compare the imported project with v2 (G3.09):
write-only roles, inherited roles with cell masking, `_exists`, presets,
upserts and `hasura.user`, over two tenants' rows.

    zig build && python3 test/permission/permission_compare.py
"""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test/replay", "test/query"):
    sys.path.insert(0, str(ROOT / directory))
import replay  # noqa: E402
sys.path.insert(0, str(ROOT / "test/mutation"))
import surface_compare  # noqa: E402
from query_compare import same  # noqa: E402

SEED = """
CREATE TABLE team (id int PRIMARY KEY, name text NOT NULL, open boolean NOT NULL);
CREATE TABLE doc (id serial PRIMARY KEY, team_id int NOT NULL REFERENCES team(id), title text NOT NULL,
    secret text, score int);
CREATE TABLE member (team_id int NOT NULL, who text NOT NULL, PRIMARY KEY (team_id, who));
CREATE TABLE note (id serial PRIMARY KEY, team_id int NOT NULL, body text NOT NULL, author text,
    UNIQUE (team_id, body));
CREATE TABLE audit (id serial PRIMARY KEY, who text NOT NULL, what text NOT NULL);
INSERT INTO team VALUES (1, 'red', true), (2, 'blue', false);
INSERT INTO doc (team_id, title, secret, score) VALUES
    (1, 'a', 's1', 10), (1, 'b', 's2', 20), (2, 'c', 's3', 30), (2, 'd', 's4', 40);
INSERT INTO member VALUES (1, 'u1'), (2, 'u2');
INSERT INTO note (team_id, body, author) VALUES (2, 'theirs', 'u2');
CREATE FUNCTION audited() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN
    INSERT INTO audit (who, what) VALUES (
        current_setting('hasura.user')::json ->> 'x-hasura-role' || ':' ||
        coalesce(current_setting('hasura.user')::json ->> 'x-hasura-user-id', '-'), NEW.body);
    RETURN NEW;
END $$;
CREATE TRIGGER note_audit AFTER INSERT OR UPDATE ON note FOR EACH ROW EXECUTE FUNCTION audited();
"""
OWN = {"author": {"_eq": "X-Hasura-User-Id"}}
MEMBER = {"_exists": {"_table": {"schema": "public", "name": "member"},
                      "_where": {"_and": [{"who": {"_eq": "X-Hasura-User-Id"}}, {"team_id": {"_eq": 1}}]}}}


def configure(_, admin):
    source = {"source": "default"}

    def call(kind, **args):
        admin({"type": kind, "args": dict(source, **args)})

    for table in ("team", "doc", "member", "note", "audit"):
        call("pg_track_table", table=table)
    call("pg_create_object_relationship", table="doc", name="team", using={"foreign_key_constraint_on": "team_id"})
    call("pg_create_array_relationship", table="team", name="docs",
         using={"foreign_key_constraint_on": {"table": "doc", "column": "team_id"}})

    def select(table, role, **permission):
        call("pg_create_select_permission", table=table, role=role, permission=permission)

    select("doc", "titles", columns=["id", "title"], filter={"score": {"_lte": 20}})
    select("doc", "secrets", columns=["id", "secret", "team_id"], filter={"score": {"_gte": 20}},
           allow_aggregations=True)
    select("team", "secrets", columns=["id", "name"], filter={})
    select("doc", "mine", columns=["id", "title", "secret"], filter={"team": {"open": {"_eq": True}}})
    select("doc", "member", columns=["id", "title"], filter=MEMBER)
    admin({"type": "add_inherited_role", "args": {"role_name": "both", "role_set": ["titles", "secrets"]}})
    admin({"type": "add_inherited_role", "args": {"role_name": "nested", "role_set": ["both", "mine"]}})

    # Writes a team's note without reading any.
    call("pg_create_insert_permission", table="note", role="writer", permission={
        "columns": ["team_id", "body"], "check": OWN, "set": {"author": "x-hasura-user-id"}})
    call("pg_create_update_permission", table="note", role="writer", permission={
        "columns": ["body"], "filter": OWN, "check": OWN})
    call("pg_create_delete_permission", table="note", role="writer", permission={"filter": OWN})
    # Reads and writes its own, and upserts.
    select("note", "author", columns=["id", "team_id", "body", "author"], filter=OWN)
    call("pg_create_insert_permission", table="note", role="author", permission={
        "columns": ["team_id", "body"], "check": OWN, "set": {"author": "x-hasura-user-id"}})
    call("pg_create_update_permission", table="note", role="author", permission={
        "columns": ["body"], "filter": OWN, "check": OWN})
    admin({"type": "add_inherited_role", "args": {"role_name": "composed", "role_set": ["writer", "titles"]}})


def prepare(admin, environment):
    exported = admin({"type": "export_metadata", "version": 2, "args": {}})["metadata"]
    with tempfile.TemporaryDirectory() as directory:
        source, catalog, native = (Path(directory) / name for name in ("v2.json", "catalog.json", "native.json"))
        source.write_text(json.dumps({"version": 3, **{k: v for k, v in exported.items() if k != "version"}}))
        subprocess.run([str(ROOT / "zig-out/bin/pg-gql-server")], check=True, timeout=60, stderr=subprocess.DEVNULL,
                       env=dict(environment, PG_GQL_EXPORT_SCHEMA_FILE=str(catalog)))
        done = subprocess.run([str(ROOT / "zig-out/bin/pg-gql"), "import", str(source), str(catalog), str(native)],
                              capture_output=True, text=True, timeout=60)
        if done.returncode != 0:
            raise RuntimeError(f"import failed ({done.returncode}):\n{done.stdout[-3000:]}{done.stderr[-1000:]}")
        return json.loads(native.read_text())


CASES = []


def case(name, query, role=None, user=None):
    headers = {}
    if role:
        headers["x-hasura-role"] = role
    if user:
        headers["x-hasura-user-id"] = user
    CASES.append({"name": name, "query": query, **({"headers": headers} if headers else {})})


ALL = "{ doc(order_by: {id: asc}) { id title secret team_id } }"
for role in ("both", "nested", "titles", "secrets"):
    case(f"{role} rows", ALL if role in ("both", "nested") else "{ doc(order_by: {id: asc}) { id } }", role)
case("masked where null", '{ doc(where: {secret: {_is_null: true}}, order_by: {id: asc}) { id title } }', "both")
case("masked where value", '{ doc(where: {secret: {_eq: "s1"}}) { id } }', "both")
case("masked not", '{ doc(where: {_not: {secret: {_eq: "s2"}}}, order_by: {id: asc}) { id } }', "both")
case("masked order", '{ doc(order_by: [{secret: desc}, {id: asc}]) { id secret } }', "both")
case("masked distinct", '{ doc(distinct_on: [title], order_by: [{title: asc}, {id: asc}]) { title id } }', "both")
case("masked aggregate", '{ doc_aggregate { aggregate { count max { secret title } count_secret: count(columns: [secret]) } } }', "both")
case("masked join", '{ doc(order_by: {id: asc}) { id team { name } } }', "both")
case("masked by key", '{ a: doc_by_pk(id: 1) { id title secret } b: doc_by_pk(id: 4) { id title secret } }', "both")
case("into masked", '{ team(order_by: {id: asc}) { id docs(order_by: {id: asc}) { id title secret } } }', "both")
case("filter through", '{ team(where: {docs: {secret: {_eq: "s1"}}}) { id } }', "both")
case("order through", '{ doc(order_by: [{team: {docs_aggregate: {count: desc}}}, {id: asc}]) { id } }', "both")
case("exists member", '{ doc(order_by: {id: asc}) { id title } }', "member", "u1")
case("exists stranger", '{ doc { id } }', "member", "u2")
case("exists unnamed", '{ doc { id } }', "member", "nobody")

case("write only insert", 'mutation { insert_note(objects: [{team_id: 1, body: "w"}]) { affected_rows } }', "writer", "u1")
case("write only foreign row", 'mutation { insert_note(objects: [{team_id: 1, body: "w2", author: "u2"}]) { affected_rows } }', "writer", "u1")
case("write only update", 'mutation { update_note(where: {}, _set: {body: "w3"}) { affected_rows } }', "writer", "u1")
case("write only returning", 'mutation { update_note(where: {}, _set: {body: "x"}) { returning { id } } }', "writer", "u1")
case("write only read", "{ note { id } }", "writer", "u1")
case("write only by key", 'mutation { insert_note_one(object: {team_id: 1, body: "one"}) { id } }', "writer", "u1")
case("write only probe", 'mutation { update_note(where: {body: {_eq: "theirs"}}, _set: {body: "seen"}) { affected_rows } }', "writer", "u1")
case("composed write", 'mutation { insert_note(objects: [{team_id: 1, body: "c"}]) { affected_rows } }', "composed", "u1")
case("composed read", "{ doc(order_by: {id: asc}) { id title } }", "composed", "u1")

case("author insert", 'mutation { insert_note(objects: [{team_id: 1, body: "mine"}]) { returning { body author } } }', "author", "u1")
case("upsert own", 'mutation { insert_note(objects: [{team_id: 1, body: "mine"}], on_conflict: {constraint: note_team_id_body_key, update_columns: [body]}) { affected_rows returning { body author } } }', "author", "u1")
case("upsert nothing", 'mutation { insert_note(objects: [{team_id: 1, body: "mine"}], on_conflict: {constraint: note_team_id_body_key, update_columns: []}) { affected_rows } }', "author", "u1")
case("upsert another's", 'mutation { insert_note(objects: [{team_id: 2, body: "theirs"}], on_conflict: {constraint: note_team_id_body_key, update_columns: [body]}) { affected_rows returning { author } } }', "author", "u1")
case("delete only mine", 'mutation { delete_note(where: {body: {_eq: "theirs"}}) { affected_rows } }', "writer", "u1")
case("admin write", 'mutation { insert_note_one(object: {team_id: 2, body: "admin"}) { body } }')
case("notes", "{ note(order_by: {id: asc}) { team_id body author } }")
case("audit", "{ audit(order_by: {id: asc}) { who what } }")


# The same tables behind a login that owns nothing, with row-level security
# reading what each write publishes. Roles are per server, not per database.
RESTRICTED = SEED + """
DO $$ BEGIN CREATE ROLE app NOSUPERUSER NOCREATEDB NOCREATEROLE; EXCEPTION WHEN duplicate_object THEN NULL; END $$;
CREATE VIEW seen AS SELECT 1 AS id, coalesce(current_setting('hasura.user', true), '') AS who;
GRANT SELECT ON team, doc, member, note, audit, seen TO app;
GRANT INSERT, UPDATE ON note TO app;
GRANT INSERT ON audit TO app;
GRANT USAGE ON SEQUENCE note_id_seq, audit_id_seq TO app;
ALTER TABLE note ENABLE ROW LEVEL SECURITY;
CREATE FUNCTION caller() RETURNS text LANGUAGE sql STABLE AS
    $$ SELECT nullif(current_setting('hasura.user', true), '')::json ->> 'x-hasura-user-id' $$;
CREATE POLICY reading ON note FOR SELECT USING (team_id = 1 OR author = caller());
CREATE POLICY adding ON note FOR INSERT WITH CHECK (author = caller());
CREATE POLICY changing ON note FOR UPDATE USING (author = caller()) WITH CHECK (author = caller());
"""


def configure_restricted(_, admin):
    configure(_, admin)
    admin({"type": "pg_track_table", "args": {"source": "default", "table": "seen"}})


def restricted_cases():
    def one(name, query, role=None, user=None):
        headers = {**({"x-hasura-role": role} if role else {}), **({"x-hasura-user-id": user} if user else {})}
        return {"name": name, "query": query, "headers": headers}

    return [
        one("rls hides", "{ note { body } }"),
        one("own write", 'mutation { insert_note(objects: [{team_id: 2, body: "r"}]) { returning { body author } } }', "author", "u1"),
        # The pooled connection must not keep the previous caller.
        one("nothing left behind", "{ seen { who } }"),
        one("own rows after", "{ note(order_by: {id: asc}) { body } }", "author", "u1"),
        one("admin names no one", 'mutation { insert_note(objects: [{team_id: 1, body: "n", author: "u1"}]) { affected_rows } }'),
        one("row security refuses", 'mutation { update_note(where: {}, _set: {body: "z"}) { affected_rows } }', "writer", "u2"),
        one("no database grant", 'mutation { delete_note(where: {}) { affected_rows } }', "writer", "u1"),
        one("audited", "{ audit(order_by: {id: asc}) { who what } }"),
    ]


# A role's published types, compared by name. Order and filter inputs of types
# the role cannot read are v2 details no document can reach.
SCHEMA = {"writer": ("mutation_root", "query_root", "note_mutation_response", "note_insert_input", "note_set_input"),
          "both": ("query_root", "mutation_root", "doc", "team", "doc_bool_exp", "doc_order_by", "doc_select_column",
                   "doc_max_fields", "doc_sum_fields"),
          "composed": ("query_root", "mutation_root", "doc", "note_mutation_response", "note_insert_input")}


def schema_differences():
    cases = [dict(name=role, query=surface_compare.QUERY, headers={"x-hasura-role": role}) for role in SCHEMA]
    failed = []
    for role, result in replay.run_engines(cases, None, SEED, configure, prepare).items():
        types = {engine: {t["name"]: t for t in result[engine]["body"]["data"]["__schema"]["types"]}
                 for engine in ("hasura", "zig")}
        for name in SCHEMA[role]:
            v2, ours = (surface_compare.members(types[engine].get(name, {})) for engine in ("hasura", "zig"))
            # Behind a role's row filter an object may be absent, so it is
            # published nullable; v2 follows the foreign key.
            if name == "doc":
                v2.pop("team", None), ours.pop("team", None)
            if v2 != ours:
                differing = {k: (v2.get(k), ours.get(k)) for k in v2.keys() | ours.keys() if v2.get(k) != ours.get(k)}
                failed.append((role, name))
                print("schema", role, name, differing)
    return failed


def main():
    observed = replay.run_engines(CASES, None, SEED, configure, prepare)
    failed, refused = [], 0
    for name, result in observed.items():
        hasura, zig = result["hasura"]["body"], result["zig"]["body"]
        if same(hasura, zig):
            refused += bool(hasura.get("errors"))
        elif hasura.get("errors") and zig.get("errors"):
            refused += 1
        else:
            failed.append(name)
            print(name, f"  hasura: {json.dumps(hasura)[:600]}", f"  zig:    {json.dumps(zig)[:600]}", sep="\n")
    print(f"{len(CASES)} cases: {len(CASES) - len(failed) - refused} agree, {refused} refused by both, {len(failed)} differ")
    for name, result in replay.run_engines(restricted_cases(), None, RESTRICTED, configure_restricted, prepare,
                                           login="app").items():
        hasura, zig = result["hasura"]["body"], result["zig"]["body"]
        if same(hasura, zig) or (hasura.get("errors") and zig.get("errors")):
            print(f"  least privilege, {name}: {json.dumps(zig)[:160]}")
        else:
            failed.append(name)
            print(name, f"  hasura: {json.dumps(hasura)[:600]}", f"  zig:    {json.dumps(zig)[:600]}", sep="\n")
    types = schema_differences()
    assert not (failed or types), (failed, types)
    print("permission comparison passed")


if __name__ == "__main__":
    main()
