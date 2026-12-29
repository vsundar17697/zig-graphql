"""Compare mutations, and the rows they leave behind, with v2 (G3.05).

    zig build && python3 test/mutation/mutation_compare.py [--report]

Cases run in order against one database per engine, so every `state` case
compares what all the writes before it left behind.
"""
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
sys.path.insert(0, str(ROOT / "test/query"))
import replay  # noqa: E402
from query_compare import same  # noqa: E402

SEED = """
CREATE TABLE author (id serial PRIMARY KEY, name text NOT NULL UNIQUE, rating int,
                     note text DEFAULT 'new', owner text, meta jsonb DEFAULT '{}');
CREATE TABLE book (id serial PRIMARY KEY, author_id int NOT NULL REFERENCES author ON DELETE CASCADE,
                   title text NOT NULL, price int, UNIQUE (author_id, title));
CREATE TABLE review (id serial PRIMARY KEY, book_id int NOT NULL REFERENCES book ON DELETE CASCADE, body text);
CREATE TABLE audit (id serial PRIMARY KEY, entry text NOT NULL);
CREATE TABLE crew (owner text, id int, name text, PRIMARY KEY (owner, id));
CREATE TABLE hand (owner text, crew_id int, name text, PRIMARY KEY (owner, name));
CREATE FUNCTION book_triggers() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_WHEN = 'AFTER' THEN
        INSERT INTO audit (entry) VALUES (TG_OP || ' ' || NEW.title);
    ELSIF NEW.title = 'skip' THEN
        RETURN NULL;
    ELSIF NEW.title LIKE 'trg%' THEN
        NEW.title := upper(NEW.title);
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER rewrite BEFORE INSERT OR UPDATE ON book FOR EACH ROW EXECUTE FUNCTION book_triggers();
CREATE TRIGGER record AFTER INSERT OR UPDATE ON book FOR EACH ROW EXECUTE FUNCTION book_triggers();
INSERT INTO author (name, rating, owner, meta) VALUES
    ('Ann', 5, 'u1', '{"tags": ["a", "b"], "n": {"x": 1}}'), ('bob', NULL, 'u2', '[1, 2, 3]');
INSERT INTO book (author_id, title, price) VALUES (1, 'Alpha', 10), (1, 'Beta', 20), (2, 'Gamma', 30);
"""
METADATA = {
    "version": 1,
    "tables": ["author", "book", "review", "audit", "crew", "hand"],
    "relationships": [
        {"source": "author", "name": "books", "target": "book", "kind": "array",
         "columns": [{"source": "id", "target": "author_id"}]},
        {"source": "book", "name": "reviews", "target": "review", "kind": "array",
         "columns": [{"source": "id", "target": "book_id"}]},
        {"source": "book", "name": "writer", "target": "author", "kind": "object",
         "columns": [{"source": "author_id", "target": "id"}]},
        {"source": "crew", "name": "hands", "target": "hand", "kind": "array",
         "columns": [{"source": "owner", "target": "owner"}, {"source": "id", "target": "crew_id"}]},
        {"source": "hand", "name": "crew", "target": "crew", "kind": "object",
         "columns": [{"source": "owner", "target": "owner"}, {"source": "crew_id", "target": "id"}]},
        {"source": "crew", "name": "namesakes", "target": "hand", "kind": "array",
         "columns": [{"source": "name", "target": "owner"}]},
    ],
    "roles": [{"name": "writer", "select": [
        {"collection": "author", "columns": ["id", "name", "rating", "note", "owner"],
         "predicate": {"owner": {"_eq": {"session": "x-hasura-user"}}}, "relationships": ["books", "book_by_author_id"],
         "insert_columns": ["name", "rating"], "insert_session_presets": {"owner": "x-hasura-user"},
         "insert_predicate": {"_or": [{"rating": {"_is_null": True}}, {"rating": {"_lt": 10}}]},
         "update_columns": ["name", "rating"],
         "update_predicate": {"_or": [{"rating": {"_is_null": True}}, {"rating": {"_lt": 10}}]},
         "allow_delete": True},
        {"collection": "book", "columns": ["id", "author_id", "title", "price"],
         "predicate": {"writer": {"owner": {"_eq": {"session": "x-hasura-user"}}}},
         "relationships": ["writer", "reviews", "author", "review_by_book_id"],
         "insert_columns": ["author_id", "title", "price"],
         "insert_predicate": {"_or": [{"price": {"_is_null": True}}, {"price": {"_lt": 100}}]}},
        {"collection": "review", "columns": ["id", "book_id", "body"],
         "predicate": {"id": {"_gt": 0}}, "relationships": ["book"],
         "insert_columns": ["body"], "insert_predicate": {"body": {"_neq": ""}}},
        {"collection": "crew", "columns": ["owner", "id", "name"], "predicate": {"owner": {"_eq": {"session": "x-hasura-user"}}}, "relationships": ["hands", "namesakes"],
         "insert_columns": ["id", "name"], "insert_session_presets": {"owner": "x-hasura-user"}, "insert_predicate": {}},
        {"collection": "hand", "columns": ["owner", "crew_id", "name"], "predicate": {"owner": {"_eq": {"session": "x-hasura-user"}}}, "relationships": ["crew"],
         "insert_columns": ["crew_id", "name"], "insert_session_presets": {"owner": "x-hasura-user"}, "insert_predicate": {}},
    ]}],
}


def configure(metadata, admin):
    def table(name):
        return {"schema": "public", "name": name}

    def session(predicate):
        return json.loads(json.dumps(predicate).replace('{"session": "x-hasura-user"}', '"X-Hasura-User"'))

    for name in metadata["tables"]:
        admin({"type": "pg_track_table", "args": {"source": "default", "table": table(name)}})
    # pg-gql also derives these from the foreign keys.
    admin({"type": "pg_create_object_relationship", "args": {
        "source": "default", "table": table("review"), "name": "book",
        "using": {"foreign_key_constraint_on": "book_id"}}})
    admin({"type": "pg_create_array_relationship", "args": {
        "source": "default", "table": table("book"), "name": "review_by_book_id",
        "using": {"foreign_key_constraint_on": {"table": table("review"), "column": "book_id"}}}})
    admin({"type": "pg_create_object_relationship", "args": {
        "source": "default", "table": table("book"), "name": "author",
        "using": {"foreign_key_constraint_on": "author_id"}}})
    admin({"type": "pg_create_array_relationship", "args": {
        "source": "default", "table": table("author"), "name": "book_by_author_id",
        "using": {"foreign_key_constraint_on": {"table": table("book"), "column": "author_id"}}}})
    for relationship in metadata["relationships"]:
        admin({"type": f"pg_create_{relationship['kind']}_relationship", "args": {
            "source": "default", "table": table(relationship["source"]), "name": relationship["name"],
            "using": {"manual_configuration": {
                "remote_table": table(relationship["target"]),
                "column_mapping": {pair["source"]: pair["target"] for pair in relationship["columns"]}}}}})

    def permit(kind, grant, permission):
        admin({"type": f"pg_create_{kind}_permission", "args": {
            "source": "default", "table": table(grant["collection"]), "role": "writer",
            "permission": permission}})

    for grant in metadata["roles"][0]["select"]:
        visible = session(grant["predicate"])
        permit("select", grant, {"columns": grant["columns"], "filter": visible})
        if "insert_columns" in grant:
            presets = {column: "X-Hasura-User" for column in grant.get("insert_session_presets", {})}
            check = session(grant["insert_predicate"])
            if not presets:
                check = {"_and": [visible, check]}
            permit("insert", grant, {"columns": grant["insert_columns"], "check": check, "set": presets})
        if "update_columns" in grant:
            permit("update", grant, {"columns": grant["update_columns"], "filter": visible,
                                     "check": session(grant["update_predicate"])})
        if grant.get("allow_delete"):
            permit("delete", grant, {"filter": visible})


CASES = []


def q(name, query, **extra):
    CASES.append(dict(name=name, query=query, **extra))


def m(name, body, **extra):
    q(name, "mutation { %s }" % body, **extra)


def writer(name, body, user="u1"):
    m(name, body, headers={"x-hasura-role": "writer", "x-hasura-user": user})


def state(after):
    q(f"state after {after}", "{ author(order_by: {id: asc}) { id name rating note owner meta } "
      "book(order_by: {id: asc}) { id author_id title price } review(order_by: {id: asc}) { id book_id body } audit(order_by: {id: asc}) { entry } }")


AUTHOR = "id name rating note owner"
BOOK = "id author_id title price"

# Inserts, defaults and returning.
m("insert defaults", 'insert_author(objects: [{name: "Cy"}, {name: "Di", note: null, rating: 2}]) '
  "{ affected_rows returning { %s meta } }" % AUTHOR)
m("insert one", 'insert_author_one(object: {name: "Eve", note: "x"}) { %s }' % AUTHOR)
m("insert nothing", "insert_author(objects: []) { affected_rows returning { id } }")
m("insert missing required", "insert_author_one(object: {rating: 1}) { id }")
m("insert duplicate", 'insert_author_one(object: {name: "Ann"}) { id }')
m("returning relationships", 'insert_book(objects: [{author_id: 1, title: "Delta", price: 5}]) '
  "{ affected_rows returning { title writer { name books(order_by: {id: asc}) { title } } } }")
state("inserts")
m("update where jsonb path", 'update_author(where: {meta: {_jsonb_path_exists: "$.tags"}}, _set: {note: "tagged"}) { affected_rows }')
m("delete where jsonb cast", 'delete_book(where: {writer: {meta: {_cast: {String: {_like: "%zzz%"}}}}}) { affected_rows }')
m("trigger rewrites and records", 'insert_book(objects: [{author_id: 2, title: "trg one"}, {author_id: 2, title: "skip"}]) '
  "{ affected_rows returning { title writer { name } } }")
m("trigger suppresses a row", 'insert_book_one(object: {author_id: 2, title: "skip"}) { id }')
m("trigger suppresses a nested child", 'insert_author_one(object: {name: "Skp", books: {data: [{title: "skip"}, '
  '{title: "kept"}]}}) { books { title } }')
m("trigger suppresses a parent row with children", 'insert_book_one(object: {author_id: 2, title: "skip", '
  "reviews: {data: [{body: \"x\"}]}}) { id }")
# Upserts.
m("upsert updates", 'insert_author(objects: [{name: "Ann", rating: 9}, {name: "Fay", rating: 1}], '
  "on_conflict: {constraint: author_name_key, update_columns: [rating]}) { affected_rows returning { %s } }" % AUTHOR)
m("upsert default columns", 'insert_author_one(object: {name: "Ann", rating: 3}, '
  "on_conflict: {constraint: author_name_key}) { id }")
m("upsert does nothing", 'insert_author_one(object: {name: "Ann", rating: 3}, '
  "on_conflict: {constraint: author_name_key, update_columns: []}) { %s }" % AUTHOR)
m("upsert where", 'insert_author(objects: [{name: "Ann", rating: 1}], on_conflict: {constraint: author_name_key, '
  "update_columns: [rating], where: {rating: {_lt: 5}}}) { affected_rows returning { id } }")
state("upserts")
# Updates.
m("update set and inc", 'update_author(where: {name: {_eq: "Ann"}}, _set: {note: "seen"}, _inc: {rating: 2}) '
  "{ affected_rows returning { %s books(order_by: {id: asc}) { title } } }" % AUTHOR)
m("update nothing matches", 'update_author(where: {id: {_eq: 999}}, _set: {note: "no"}) { affected_rows returning { id } }')
m("update missing pk", 'update_author_by_pk(pk_columns: {id: 999}, _set: {note: "no"}) { id }')
m("update by pk", 'update_book_by_pk(pk_columns: {id: 1}, _set: {price: null}) { %s writer { name } }' % BOOK)
m("update without operators", "update_author(where: {id: {_eq: 1}}) { affected_rows returning { id } }")
m("update empty set", "update_author(where: {id: {_eq: 1}}, _set: {}) { affected_rows returning { id } }")
m("update same column twice", "update_author(where: {id: {_eq: 1}}, _set: {rating: 1}, _inc: {rating: 1}) "
  "{ affected_rows }")
m("jsonb append", 'update_author_by_pk(pk_columns: {id: 1}, _append: {meta: {added: true}}) { meta }')
m("jsonb prepend", 'update_author_by_pk(pk_columns: {id: 2}, _prepend: {meta: [0]}) { meta }')
m("jsonb delete key", 'update_author_by_pk(pk_columns: {id: 1}, _delete_key: {meta: "added"}) { meta }')
m("jsonb delete elem", "update_author_by_pk(pk_columns: {id: 2}, _delete_elem: {meta: -1}) { meta }")
m("jsonb delete path", 'update_author_by_pk(pk_columns: {id: 1}, _delete_at_path: {meta: ["n", "x"]}) { meta }')
m("update many", "update_author_many(updates: ["
  "{where: {id: {_eq: 1}}, _inc: {rating: 1}}, "
  '{where: {rating: {_gte: 0}}, _set: {note: "many"}}, '
  "{where: {id: {_eq: 999}}, _set: {rating: 0}}]) { affected_rows returning { id rating note } }")
m("update many empty", "update_author_many(updates: []) { affected_rows }")
m("update many rolls back", 'update_author_many(updates: [{where: {id: {_eq: 1}}, _set: {note: "gone"}}, '
  '{where: {id: {_eq: 2}}, _set: {name: "Ann"}}]) { affected_rows }')
state("updates")
# Nested inserts.
m("nested array", 'insert_author_one(object: {name: "Gil", books: {data: [{title: "G1"}, {title: "G2", price: 4}]}}) '
  "{ %s books(order_by: {id: asc}) { %s } }" % (AUTHOR, BOOK))
m("nested array, columns differ", 'insert_author_one(object: {name: "Gus", books: {data: [{title: "V1"}, {title: "V2", price: 4}, '
  '{price: 6, title: "V3"}, {title: "V4", price: null}]}}) { books(order_by: {title: asc}) { title price } }')
m("nested array of many", 'insert_author(objects: [{name: "Lot", books: {data: [%s]}}]) '
  "{ affected_rows returning { books_aggregate { aggregate { count } } } }" % ", ".join('{title: "L%03d"}' % n for n in range(205)))
m("nested array of many, last fails", 'insert_author(objects: [{name: "Lou", books: {data: [%s]}}]) '
  "{ affected_rows }" % ", ".join('{title: "L%03d"}' % (n % 204) for n in range(205)))
m("nested object", 'insert_book(objects: [{title: "H1", writer: {data: {name: "Hal"}}}, '
  '{title: "I1", writer: {data: {name: "Ivy", rating: 3}}}]) '
  "{ affected_rows returning { title writer { name rating } } }")
m("nested two levels", 'insert_book_one(object: {title: "J1", writer: {data: {name: "Jo", '
  'books: {data: [{title: "J2"}]}}}}) { title writer { name books(order_by: {title: asc}) { title } } }')
m("nested empty array", 'insert_author(objects: [{name: "Kim", books: {data: []}}]) { affected_rows }')
m("nested child fails", 'insert_author_one(object: {name: "Ned", books: {data: [{title: "N"}, {title: "N"}]}}) { id }')
m("nested upsert parent", 'insert_book_one(object: {title: "O1", writer: {data: {name: "Ann", rating: 4}, '
  "on_conflict: {constraint: author_name_key, update_columns: [rating]}}}) { title writer { id rating } }")
m("nested parent kept out", 'insert_book(objects: [{title: "P1", writer: {data: {name: "Ann"}, '
  "on_conflict: {constraint: author_name_key, update_columns: []}}}]) { affected_rows }")
m("nested child conflict ignored", 'insert_author(objects: [{name: "Ann", books: {data: [{title: "Alpha", price: 1}, '
  '{title: "Q1"}], on_conflict: {constraint: book_author_id_title_key, update_columns: [price]}}}], '
  "on_conflict: {constraint: author_name_key, update_columns: [rating]}) "
  "{ affected_rows returning { name books(order_by: {title: asc}) { title price } } }")
q("nested variables", "mutation($objects: [author_insert_input!]!) { insert_author(objects: $objects) "
  "{ affected_rows returning { name books(order_by: {title: asc}) { title } } } }",
  variables={"objects": [{"name": "Rex", "books": {"data": [{"title": "R1"}]}}]})
state("nested inserts")
# Roots are one transaction.
m("last root fails", 'first: insert_author_one(object: {name: "Sam"}) { id } '
  'second: insert_author_one(object: {name: "Ann"}) { id }')
m("roots see earlier roots", 'insert_author_one(object: {name: "Tia"}) { name } '
  'update_author(where: {name: {_eq: "Tia"}}, _set: {rating: 7}) { affected_rows }')
state("transactions")
m("update many only empty", "update_author_many(updates: [{where: {id: {_eq: 1}}}]) "
  "{ affected_rows returning { name books(order_by: {id: asc}) { title } } }")
m("update many partly empty", "update_author_many(updates: [{where: {id: {_eq: 1}}}, "
  "{where: {id: {_eq: 2}}, _inc: {rating: 1}}, {where: {id: {_eq: 1}}, _set: {}}]) { affected_rows returning { id } }")
# Permissions: insert and update checks apply to different branches.
writer("role insert", 'insert_author_one(object: {name: "Uma", rating: 1}) { id name owner }')
writer("role insert check fails", 'insert_author_one(object: {name: "Vic", rating: 50}) { id }')
writer("role preset column", 'insert_author_one(object: {name: "Wyn", owner: "u2"}) { id }')
writer("role nested", 'insert_author_one(object: {name: "Xan", books: {data: [{title: "X1", price: 3}]}}) '
  "{ name books { title } }")
# The key both rows share is one the role presets.
writer("role nested, a preset in the link", 'insert_crew_one(object: {id: 1, name: "C1", hands: {data: [{name: "H1"}, {name: "H2"}]}}) '
  "{ owner hands(order_by: {name: asc}) { owner crew_id name } }")
writer("role nested object, a preset in the link", 'insert_hand_one(object: {name: "H3", crew: {data: {id: 2, name: "C2"}}}) { owner crew { owner id name } }')
q("state after presets in links", "{ crew(order_by: {id: asc}) { owner id name } hand(order_by: {name: asc}) { owner crew_id name } }")
writer("role nested, a link against the preset", 'insert_crew_one(object: {id: 3, name: "u2", namesakes: {data: [{crew_id: 1, name: "H4"}]}}) { id namesakes { owner name } }')
writer("role nested child check fails", 'insert_author_one(object: {name: "Yul", books: {data: [{title: "Y1", price: 500}]}}) '
  "{ id }")
writer("role nested children, one fails", 'insert_author_one(object: {name: "Yan", books: {data: [{title: "Y2", price: 3}, '
  '{title: "Y3", price: 500}]}}) { id }')
writer("role book for another owner", 'insert_book_one(object: {author_id: 2, title: "Z1"}) { id }')
writer("role nested review", 'insert_book_one(object: {author_id: 1, title: "W1", reviews: {data: [{body: "ok"}]}}) '
  "{ title reviews { body book_id } }")
writer("role review cannot name its book", 'insert_review_one(object: {book_id: 1, body: "no"}) { id }')
writer("role nested review sets book", 'insert_book_one(object: {author_id: 1, title: "W2", '
  'reviews: {data: [{book_id: 2, body: "no"}]}}) { title }')
writer("role nested review on another's book", 'insert_book_one(object: {author_id: 2, title: "W3", '
  'reviews: {data: [{body: "no"}]}}) { title }')
writer("role nested own parent", 'insert_book_one(object: {title: "Z2", writer: {data: {name: "Zed"}}}) '
  "{ title writer { name owner } }")
writer("role upsert update check fails", 'insert_author_one(object: {name: "Uma", rating: 60}, '
  "on_conflict: {constraint: author_name_key, update_columns: [rating]}) { id }")
writer("role upsert another owner", 'insert_author(objects: [{name: "bob", rating: 2}], '
  "on_conflict: {constraint: author_name_key, update_columns: [rating]}) { affected_rows }")
writer("role update check fails", 'update_author(where: {name: {_eq: "Uma"}}, _set: {rating: 70}) { affected_rows }')
writer("role update hidden rows", 'update_author(where: {name: {_eq: "bob"}}, _set: {rating: 1}) { affected_rows returning { id } }')
writer("role update many", 'update_author_many(updates: [{where: {name: {_eq: "Uma"}}, _inc: {rating: 2}}, '
  '{where: {name: {_eq: "bob"}}, _set: {rating: 1}}]) { affected_rows returning { name rating } }')
writer("role update many check fails", 'update_author_many(updates: [{where: {name: {_eq: "Uma"}}, _set: {rating: 1}}, '
  '{where: {name: {_eq: "Xan"}}, _set: {rating: 90}}]) { affected_rows }')
writer("role upsert ignore without update permission", 'insert_book(objects: [{author_id: 1, title: "Alpha"}], '
  "on_conflict: {constraint: book_author_id_title_key, update_columns: []}) { affected_rows }")
writer("role upsert update without permission", 'insert_book(objects: [{author_id: 1, title: "Alpha"}], '
  "on_conflict: {constraint: book_author_id_title_key, update_columns: [price]}) { affected_rows }")
writer("role delete hidden", "delete_author_by_pk(id: 2) { id }")
state("permissions")
# Deletes.
m("returning aliases", 'insert_book(objects: [{author_id: 2, title: "Ret"}]) { a: returning { t: title writer { n: name '
  '__typename books_aggregate { aggregate { count } } } __typename } b: returning { id } n: affected_rows }')
m("delete by pk", "delete_book_by_pk(id: 1) { %s writer { name } }" % BOOK)
m("update by pk without operators", "update_book_by_pk(pk_columns: {id: 2}) { id title }")
m("delete missing pk", "delete_book_by_pk(id: 999) { id }")
m("delete where cascades", 'delete_author(where: {name: {_eq: "Gil"}}) '
  "{ affected_rows returning { name books(order_by: {id: asc}) { title } } }")
m("delete nothing", "delete_author(where: {id: {_eq: 999}}) { affected_rows returning { id } }")
state("deletes")
# Refused here before anything runs; v2 inserts a row first and uses up its id,
# so these come last.
m("nested key and relationship", 'insert_book_one(object: {title: "L1", author_id: 1, '
  'writer: {data: {name: "Lu"}}}) { id }')
m("nested child sets key", 'insert_author_one(object: {name: "Mo", books: {data: [{title: "M1", author_id: 1}]}}) { id }')
m("nested object sets linked key", 'insert_book_one(object: {title: "L2", writer: {data: {name: "Lv", '
  'books: {data: [{title: "M2", author_id: 1}]}}}}) { id }')
state("refusals")


NOTHING = {"affected_rows": 0, "returning": []}
# Writes that set nothing. v2 answers no entries at all when every one is
# empty, fails when only some are, and returns `{}` for a row by key. pg-gql
# answers each with what it did: nothing. And where the role presets another value
# than a link's, v2 writes a child that is not its parent's; pg-gql refuses.
DIFFERENT = {
    "update many only empty": {"data": {"update_author_many": [NOTHING]}},
    "update many partly empty": {"data": {"update_author_many": [
        NOTHING, {"affected_rows": 1, "returning": [{"id": 2}]}, NOTHING]}},
    "update by pk without operators": {"data": {"update_book_by_pk": None}},
    "role nested, a link against the preset": {"errors": [{
        "message": "a nested insert gives a column that its relationship already determines",
        "extensions": {"path": "$.selectionSet.insert_crew_one.args.object", "code": "validation-failed"}}]},
}


REF = "type { kind name ofType { kind name ofType { kind name ofType { kind name } } } }"
SHAPE = "{ __type(name: \"%%s\") { kind fields { name args { name %s } %s } inputFields { name %s } } }" % (REF, REF, REF)
INPUTS = ["author_insert_input", "book_insert_input", "review_insert_input", "author_obj_rel_insert_input",
          "author_arr_rel_insert_input", "book_obj_rel_insert_input", "book_arr_rel_insert_input",
          "review_arr_rel_insert_input", "review_obj_rel_insert_input", "author_on_conflict", "review_on_conflict",
          "author_updates", "author_set_input", "author_mutation_response"]
for role, headers in (("admin", {}), ("writer", {"x-hasura-role": "writer", "x-hasura-user": "u1"})):
    for name in ["mutation_root"] + INPUTS:
        q(f"{role} schema of {name}", SHAPE % name, headers=headers, unordered=True)


def main():
    wanted = sys.argv[1:]
    observed = replay.run_engines(CASES, METADATA, SEED, configure)
    failed, refused = [], 0
    for name, result in observed.items():
        hasura, zig = result["hasura"]["body"], result["zig"]["body"]
        if name in DIFFERENT:
            assert zig == DIFFERENT[name] and hasura != zig, (name, hasura, zig)
        if same(hasura, zig) or name in DIFFERENT:
            continue
        # Refusals are worded differently; both must refuse.
        if hasura.get("errors") and zig.get("errors"):
            refused += 1
            if wanted == ["--report"]:
                print("refused:", name, zig["errors"][0]["message"][:70], "| v2:", hasura["errors"][0]["message"][:90])
            continue
        failed.append(name)
        print(name, f"  hasura: {json.dumps(hasura)}", f"  zig:    {json.dumps(zig)}", sep="\n")
    print(f"{len(CASES)} cases: {len(CASES) - len(failed) - refused} agree, {refused} refused by both, "
          f"{len(failed)} differ")
    assert wanted == ["--report"] or not failed, failed


if __name__ == "__main__":
    main()
