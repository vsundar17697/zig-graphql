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
    # Each write reaches rows of its own, not the rows read.
    select("doc", "editor", columns=["id", "team_id", "title", "score"], filter={"team_id": {"_eq": 1}})
    call("pg_create_insert_permission", table="doc", role="editor", permission={
        "columns": ["team_id", "title", "score"], "check": {"score": {"_lt": 100}}})
    call("pg_create_update_permission", table="doc", role="editor", permission={
        "columns": ["title", "score"], "filter": {"score": {"_gte": 20}}, "check": {"score": {"_lte": 50}}})
    call("pg_create_delete_permission", table="doc", role="editor", permission={"filter": {"score": {"_gte": 40}}})
    # Adds to any team, reads and changes one; upserts cross the two scopes.
    team_one = {"team_id": {"_eq": 1}}
    select("note", "poster", columns=["id", "team_id", "body", "author"], filter=team_one)
    call("pg_create_insert_permission", table="note", role="poster", permission={
        "columns": ["team_id", "body"], "check": {}, "set": {"author": "x-hasura-user-id"}})
    call("pg_create_update_permission", table="note", role="poster", permission={
        "columns": ["body"], "filter": team_one, "check": None})
    # The reverse: adds only where it reads, changes anywhere.
    select("note", "fixer", columns=["id", "team_id", "body", "author"], filter=team_one)
    call("pg_create_insert_permission", table="note", role="fixer", permission={
        "columns": ["team_id", "body"], "check": team_one, "set": {"author": "x-hasura-user-id"}})
    call("pg_create_update_permission", table="note", role="fixer", permission={
        "columns": ["body"], "filter": {}, "check": None})
    # Its insert and update checks admit no row in common.
    select("note", "grader", columns=["id", "team_id", "body", "author"], filter={})
    call("pg_create_insert_permission", table="note", role="grader", permission={
        "columns": ["team_id", "body"], "check": {"team_id": {"_eq": 1}}, "set": {"author": "x-hasura-user-id"}})
    call("pg_create_update_permission", table="note", role="grader", permission={
        "columns": ["body"], "filter": {}, "check": {"team_id": {"_eq": 2}}})
    # A stated check that admits everything is not the same as no check.
    select("note", "lenient", columns=["id", "team_id", "body", "author"], filter={})
    call("pg_create_insert_permission", table="note", role="lenient", permission={
        "columns": ["team_id", "body"], "check": {"team_id": {"_eq": 1}}, "set": {"author": "x-hasura-user-id"}})
    call("pg_create_update_permission", table="note", role="lenient", permission={
        "columns": ["body"], "filter": {}, "check": {}})
    # Membership of an open team, to read and to write.
    open_member = {"_exists": {"_table": {"schema": "public", "name": "member"}, "_where": {"_and": [
        {"who": {"_eq": "X-Hasura-User-Id"}},
        {"_exists": {"_table": {"schema": "public", "name": "team"}, "_where": {"open": {"_eq": True}}}}]}}}
    select("note", "nested_member", columns=["id", "team_id", "body"], filter=open_member)
    call("pg_create_update_permission", table="note", role="nested_member", permission={
        "columns": ["body"], "filter": {"_and": [open_member, {"team_id": {"_eq": 2}}]}, "check": open_member})
    # `writer`'s writes exactly, behind a wider read; composed with `author`.
    select("note", "overseer", columns=["id", "team_id", "body", "author"], filter={})
    call("pg_create_insert_permission", table="note", role="overseer", permission={
        "columns": ["team_id", "body"], "check": OWN, "set": {"author": "x-hasura-user-id"}})
    call("pg_create_update_permission", table="note", role="overseer", permission={
        "columns": ["body"], "filter": OWN, "check": OWN})
    admin({"type": "add_inherited_role", "args": {"role_name": "twice", "role_set": ["author", "overseer"]}})
    # Parents holding different operations behind different reads, and two
    # whose updates disagree while their deletes do not.
    select("note", "adder", columns=["id", "team_id", "body", "author"], filter={"team_id": {"_eq": 2}})
    call("pg_create_insert_permission", table="note", role="adder", permission={
        "columns": ["team_id", "body"], "check": {"team_id": {"_eq": 1}}, "set": {"author": "x-hasura-user-id"}})
    select("note", "remover", columns=["id", "body"], filter={"team_id": {"_eq": 1}})
    call("pg_create_delete_permission", table="note", role="remover", permission={"filter": OWN})
    admin({"type": "add_inherited_role", "args": {"role_name": "split", "role_set": ["adder", "remover"]}})
    admin({"type": "add_inherited_role", "args": {"role_name": "torn", "role_set": ["author", "fixer"]}})
    # Writes only a trusted backend may ask for.
    select("note", "service", columns=["id", "team_id", "body"], filter={})
    call("pg_create_insert_permission", table="note", role="service", permission={
        "columns": ["team_id", "body"], "check": {}, "backend_only": True})
    call("pg_create_update_permission", table="note", role="service", permission={
        "columns": ["body"], "filter": {}, "check": None})
    call("pg_create_delete_permission", table="note", role="service", permission={"filter": {}, "backend_only": True})
    # Rows it may reach, through root fields it mostly may not use.
    select("doc", "keyed", columns=["id", "title", "team_id"], filter={}, allow_aggregations=True,
           query_root_fields=["select_by_pk"])
    select("team", "keyed", columns=["id", "name"], filter={}, query_root_fields=[])
    call("pg_create_select_permission", table="note", role="keyed", permission={
        "columns": ["id", "body"], "filter": {}, "allow_aggregations": True,
        "query_root_fields": ["select_aggregate"]})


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
for name, query in (
        ("update beyond reads", 'mutation { update_doc(where: {}, _set: {title: "u"}) { affected_rows returning { id team_id score } } }'),
        ("update check fails", 'mutation { update_doc(where: {score: {_eq: 20}}, _set: {score: 99}) { affected_rows } }'),
        ("update by key beyond reads", 'mutation { update_doc_by_pk(pk_columns: {id: 4}, _set: {title: "k"}) { id team_id } }'),
        ("update by key outside filter", 'mutation { update_doc_by_pk(pk_columns: {id: 1}, _set: {title: "n"}) { id } }'),
        ("insert beyond reads", 'mutation { insert_doc_one(object: {team_id: 2, title: "new", score: 5}) { team_id score } }'),
        ("insert check alone", 'mutation { insert_doc_one(object: {team_id: 1, title: "big", score: 200}) { id } }'),
        ("delete by key outside filter", 'mutation { delete_doc_by_pk(id: 3) { id } }'),
        ("delete beyond reads", 'mutation { delete_doc(where: {}) { affected_rows returning { id team_id } } }'),
        ("editor reads", "{ doc(order_by: {id: asc}) { id title score } }")):
    case(name, query, "editor", "u1")
UPSERT = ('mutation { insert_note(objects: [{team_id: %s, body: "%s"}], on_conflict: {constraint: '
          'note_team_id_body_key, update_columns: [body]}) { affected_rows returning { team_id body author } } }')
for name, role, team, body in (
        ("upsert new row beyond reads", "poster", 2, "far"), ("upsert filtered out", "poster", 2, "theirs"),
        ("upsert within reads", "poster", 1, "mine"), ("upsert changes beyond reads", "fixer", 2, "theirs"),
        ("upsert new within insert check", "fixer", 1, "fixed"), ("upsert new outside insert check", "fixer", 2, "stray")):
    case(name, UPSERT % (team, body), role, "u1")
for name, rows in (
        ("new row under the insert check", '{team_id: 1, body: "g1"}'),
        ("old row under the update check", '{team_id: 2, body: "theirs"}'),
        ("one of each", '{team_id: 1, body: "g2"}, {team_id: 2, body: "admin"}'),
        ("new row under the update check", '{team_id: 2, body: "g3"}'),
        ("old row under the insert check", '{team_id: 1, body: "mine"}')):
    case(name, "mutation { insert_note(objects: [%s], on_conflict: {constraint: note_team_id_body_key, "
         "update_columns: [body]}) { affected_rows returning { team_id body author } } }" % rows, "grader", "u1")
case("empty update check", 'mutation { insert_note(objects: [{team_id: 2, body: "theirs"}], on_conflict: {constraint: '
     'note_team_id_body_key, update_columns: [body]}) { affected_rows } }', "lenient", "u1")
# The same writes by the second team's caller.
for name, query, role in (
        ("second insert", 'mutation { insert_note(objects: [{team_id: 2, body: "w"}, {team_id: 2, body: "v"}]) { affected_rows } }', "writer"),
        ("second update", 'mutation { update_note(where: {}, _set: {body: "u"}) { affected_rows } }', "writer"),
        ("second delete", 'mutation { delete_note(where: {body: {_eq: "u"}}) { affected_rows } }', "writer"),
        ("second upsert", 'mutation { insert_note(objects: [{team_id: 2, body: "theirs"}], on_conflict: {constraint: '
                          'note_team_id_body_key, update_columns: [body]}) { affected_rows returning { author } } }', "author"),
        ("second reads", "{ note(order_by: {id: asc}) { team_id body } }", "author")):
    case(name, query, role, "u2")
for user in ("u1", "u2", "nobody"):
    case(f"nested exists read {user}", "{ note(order_by: {id: asc}) { body } }", "nested_member", user)
    case(f"nested exists write {user}", 'mutation { update_note(where: {body: {_eq: "admin"}}, _set: {body: "admin"}) '
         "{ affected_rows } }", "nested_member", user)
for name, query in (
        ("composed twice insert", 'mutation { insert_note(objects: [{team_id: 1, body: "t"}]) { affected_rows } }'),
        ("composed twice update", 'mutation { update_note(where: {body: {_in: ["t", "theirs"]}}, _set: {body: "t2"}) { affected_rows } }'),
        ("composed twice delete", 'mutation { delete_note(where: {}) { affected_rows } }'),
        ("composed twice reads", "{ note(order_by: {id: asc}) { team_id body } }")):
    case(name, query, "twice", "u1")
for name, query, role in (
        ("split insert", 'mutation { insert_note(objects: [{team_id: 1, body: "s"}]) { affected_rows } }', "split"),
        ("split delete", 'mutation { delete_note(where: {body: {_in: ["s", "far"]}}) { affected_rows returning { body } } }', "split"),
        ("split update", 'mutation { update_note(where: {}, _set: {body: "no"}) { affected_rows } }', "split"),
        ("torn update", 'mutation { update_note(where: {body: {_eq: "mine"}}, _set: {body: "torn"}) { affected_rows } }', "torn"),
        ("torn insert", 'mutation { insert_note(objects: [{team_id: 1, body: "torn"}]) { affected_rows } }', "torn")):
    case(name, query, role, "u1")
BACKEND = 'mutation { insert_note(objects: [{team_id: 1, body: "%s"}]) { affected_rows } }'
for name, query, asked in (
        ("backend insert unasked", BACKEND % "b0", None), ("backend insert declined", BACKEND % "b1", "false"),
        ("backend insert", BACKEND % "b2", "true"),
        ("backend upsert", 'mutation { insert_note(objects: [{team_id: 1, body: "b2"}], on_conflict: {constraint: '
                           'note_team_id_body_key, update_columns: [body]}) { affected_rows } }', "true"),
        ("frontend update", 'mutation { update_note(where: {body: {_eq: "b2"}}, _set: {body: "b3"}) { affected_rows } }', None),
        ("backend delete unasked", 'mutation { delete_note(where: {body: {_eq: "b3"}}) { affected_rows } }', None),
        ("backend delete", 'mutation { delete_note(where: {body: {_eq: "b3"}}) { affected_rows } }', "true")):
    case(name, query, "service", "u1")
    if asked:
        CASES[-1]["headers"]["x-hasura-use-backend-only-permissions"] = asked
for name, query in (
        ("by key only", '{ doc_by_pk(id: 1) { id title team { name } } }'),
        ("list withheld", '{ doc { id } }'),
        ("aggregate withheld", '{ doc_aggregate { aggregate { count } } }'),
        ("aggregate only", '{ note_aggregate { aggregate { count } } }'),
        ("aggregate not list", '{ note { id } }'),
        ("no roots", '{ team { id } }')):
    case(name, query, "keyed")
case("docs after", "{ doc(order_by: {id: asc}) { id team_id title score } }")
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
          "composed": ("query_root", "mutation_root", "doc", "note_mutation_response", "note_insert_input"),
          "service": ("query_root", "mutation_root"), "service backend": ("query_root", "mutation_root"),
          "keyed": ("query_root", "doc", "team")}


def schema_differences():
    cases = [dict(name=role, query=surface_compare.QUERY, headers={"x-hasura-role": role.split()[0]}) for role in SCHEMA]
    for case_ in cases:
        if case_["name"].endswith(" backend"):
            case_["headers"]["x-hasura-use-backend-only-permissions"] = "true"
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
