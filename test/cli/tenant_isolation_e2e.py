"""Tenant isolation (G3.22). Three independent projects, each served to two
tenants by a server each. Identical reads and writes must end in the same rows,
errors, SQL statements and pool state; nothing one tenant does may show in the
other, and nothing signed or issued for one is taken by the other.

    zig build && python3 test/cli/tenant_isolation_e2e.py
"""
import base64
from concurrent.futures import ThreadPoolExecutor
import contextlib
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tempfile
import time
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
from replay import POSTGRES, docker, free_port, http_ok, port, post, wait  # noqa: E402

BIN = ROOT / "zig-out/bin"
TENANTS = ("north", "south")


def grant(table, columns, predicate=None, writes=True, reaches=()):
    out = {"collection": table, "columns": columns, "predicate": predicate or {}, "relationships": list(reaches)}
    if writes:
        out.update(insert_columns=columns, update_columns=columns, allow_delete=True)
    return out


def relation(source, name, target, kind, column, other):
    return {"source": source, "name": name, "target": target, "kind": kind, "columns": [{"source": column, "target": other}]}


def project(tables, relationships, grants, pages, identified):
    return {"version": 1, "tables": tables, "relationships": relationships, "pages": pages,
            "global_ids": [{"table": table, "type": kind} for table, kind in identified],
            "roles": [{"name": "member", "select": grants}]}


SHOWN = {"shown": {"_eq": True}}

# Integer keys, nested inserts and upserts; a schema per tenant.
SHOP = {
    "name": "shop", "isolation": "schema",
    "ddl": """CREATE TABLE orders (id int PRIMARY KEY, customer text NOT NULL, total int NOT NULL DEFAULT 0);
CREATE TABLE order_line (order_id int REFERENCES orders ON DELETE CASCADE, n int, sku text NOT NULL, PRIMARY KEY (order_id, n));
CREATE TABLE note (id int PRIMARY KEY, order_id int REFERENCES orders ON DELETE CASCADE, body text NOT NULL, shown boolean NOT NULL);
""",
    "seed": """INSERT INTO orders VALUES (1, 'ann', 10), (2, 'bob', 20), (3, 'cy', 30);
INSERT INTO order_line VALUES (1, 1, 'a'), (1, 2, 'b'), (2, 1, 'c');
INSERT INTO note VALUES (1, 1, 'open', true), (2, 1, 'sealed', false);
""",
    "tables": ("orders", "order_line", "note"),
    "metadata": project(
        ["orders", "order_line", "note"],
        [relation("orders", "lines", "order_line", "array", "id", "order_id"), relation("orders", "notes", "note", "array", "id", "order_id")],
        [grant("orders", ["id", "customer", "total"], reaches=["lines", "notes"]), grant("order_line", ["order_id", "n", "sku"]),
         grant("note", ["id", "body", "order_id"], SHOWN, writes=False)],
        ["orders"], [("orders", "order")]),
    "steps": [
        "{ orders(order_by: {id: asc}) { id customer total lines(order_by: {n: asc}) { sku } notes { body } } }",
        'mutation { insert_orders_one(object: {id: 4, customer: "di", lines: {data: [{n: 1, sku: "d"}, {n: 2, sku: "e"}]}}) { id lines(order_by: {n: asc}) { sku } } }',
        'mutation { insert_orders_one(object: {id: 1, customer: "again"}) { id } }',
        'mutation { insert_orders(objects: [{id: 1, customer: "ann2", total: 11}], on_conflict: {constraint: orders_pkey, update_columns: [customer, total]}) { affected_rows returning { id customer } } }',
        'mutation { insert_orders_one(object: {id: 5, customer: "ed", lines: {data: [{n: 1, sku: "x"}, {n: 1, sku: "y"}]}}) { id } }',
        'mutation { update_orders(where: {notes: {body: {_eq: "sealed"}}}, _set: {total: 99}) { affected_rows } }',
        'mutation { update_orders(where: {lines: {sku: {_eq: "c"}}}, _inc: {total: 1}) { affected_rows returning { total } } }',
        "mutation { delete_orders_by_pk(id: 3) { id customer } }",
        "{ orders(where: {notes: {}}, order_by: {id: asc}) { id notes { id body } } orders_by_pk(id: 3) { id } }",
        "{ note(order_by: {id: asc}) { id body } }",
    ],
    "page": ("orders", "{id: asc}", "id"),
    "identified": ("orders", "id customer"),
    "write": ['mutation { update_orders(where: {}, _set: {customer: "%s"}) { affected_rows } }',
              'mutation { insert_orders_one(object: {id: 50, customer: "%s", lines: {data: [{n: 1, sku: "z"}]}}) { id } }',
              'mutation { delete_order_line(where: {sku: {_eq: "a"}}) { affected_rows } }'],
    "mark": 'mutation { update_orders(where: {}, _set: {customer: "%s"}) { affected_rows } }',
    "read": ("{ orders(order_by: {id: asc}) { customer } }", "orders", "customer"),
}

# Composite and UUID keys; a database per tenant.
TASKS = {
    "name": "tasks", "isolation": "database",
    "ddl": """CREATE TABLE board (id uuid PRIMARY KEY, name text NOT NULL UNIQUE);
CREATE TABLE task (board_id uuid REFERENCES board, number int, title text NOT NULL, done boolean NOT NULL DEFAULT false, PRIMARY KEY (board_id, number));
CREATE TABLE audit (id int PRIMARY KEY, board_id uuid REFERENCES board, entry text NOT NULL, shown boolean NOT NULL);
""",
    "seed": """INSERT INTO board VALUES ('00000000-0000-4000-8000-000000000001', 'home');
INSERT INTO task VALUES ('00000000-0000-4000-8000-000000000001', 1, 'sweep', false), ('00000000-0000-4000-8000-000000000001', 2, 'mop', true);
INSERT INTO audit VALUES (1, '00000000-0000-4000-8000-000000000001', 'made', true), (2, '00000000-0000-4000-8000-000000000001', 'secret', false);
""",
    "tables": ("board", "task", "audit"),
    "metadata": project(
        ["board", "task", "audit"],
        [relation("board", "tasks", "task", "array", "id", "board_id"), relation("board", "audits", "audit", "array", "id", "board_id")],
        [grant("board", ["id", "name"], reaches=["tasks", "audits"]), grant("task", ["board_id", "number", "title", "done"], reaches=["board"]),
         grant("audit", ["id", "board_id", "entry"], SHOWN, writes=False)],
        ["task"], [("task", "task")]),
    "steps": [
        "{ board { id name tasks(order_by: {number: asc}) { number title done } audits { entry } } }",
        'mutation { insert_board_one(object: {id: "00000000-0000-4000-8000-000000000002", name: "work", tasks: {data: [{number: 1, title: "ship"}]}}) { name tasks { title board { name } } } }',
        'mutation { insert_board_one(object: {id: "00000000-0000-4000-8000-000000000003", name: "home"}) { id } }',
        'mutation { insert_task(objects: [{board_id: "00000000-0000-4000-8000-000000000001", number: 1, title: "dust", done: true}], on_conflict: {constraint: task_pkey, update_columns: [title, done]}) { affected_rows returning { title done } } }',
        'mutation { update_task_by_pk(pk_columns: {board_id: "00000000-0000-4000-8000-000000000001", number: 2}, _set: {done: false}) { number done } }',
        'mutation { update_task(where: {board: {audits: {entry: {_eq: "secret"}}}}, _set: {title: "leak"}) { affected_rows } }',
        'mutation { delete_task_by_pk(board_id: "00000000-0000-4000-8000-000000000001", number: 9) { number } }',
        '{ task_by_pk(board_id: "not-a-uuid", number: 1) { title } }',
        "{ task(order_by: [{title: asc}]) { number title done board { name audits { entry } } } }",
    ],
    "page": ("task", "{number: asc}", "number"),
    "identified": ("task", "number title"),
    "write": ['mutation { update_task(where: {}, _set: {title: "%s"}) { affected_rows } }',
              'mutation { insert_board_one(object: {id: "00000000-0000-4000-8000-000000000050", name: "%s"}) { id } }',
              "mutation { delete_task(where: {number: {_eq: 2}}) { affected_rows } }"],
    "mark": 'mutation { update_task(where: {}, _set: {title: "%s"}) { affected_rows } }',
    "read": ("{ task(order_by: [{board_id: asc}, {number: asc}]) { title } }", "task", "title"),
}

# Text and 64-bit keys; a schema per tenant.
LIBRARY = {
    "name": "library", "isolation": "schema",
    "ddl": """CREATE TABLE author (code text PRIMARY KEY, name text NOT NULL);
CREATE TABLE book (id bigint PRIMARY KEY, author_code text NOT NULL REFERENCES author, title text NOT NULL, price numeric);
CREATE TABLE review (id int PRIMARY KEY, book_id bigint NOT NULL REFERENCES book, stars int NOT NULL, shown boolean NOT NULL);
""",
    "seed": """INSERT INTO author VALUES ('le', 'Le'), ('wu', 'Wu');
INSERT INTO book VALUES (9223372036854775000, 'le', 'Sea', 12.50), (2, 'wu', 'Sky', NULL), (3, 'wu', 'Sun', 7);
INSERT INTO review VALUES (1, 2, 5, true), (2, 2, 1, false), (3, 3, 4, true);
""",
    "tables": ("author", "book", "review"),
    "metadata": project(
        ["author", "book", "review"],
        [relation("author", "books", "book", "array", "code", "author_code"), relation("book", "reviews", "review", "array", "id", "book_id")],
        [grant("author", ["code", "name"], reaches=["books"]), grant("book", ["id", "author_code", "title", "price"], reaches=["reviews", "author_by_author_code"]),
         grant("review", ["id", "book_id", "stars"], SHOWN)],
        ["book"], [("book", "book")]),
    "steps": [
        "{ author(order_by: {code: asc}) { name books(order_by: {title: asc}) { id title price reviews { stars } } } }",
        'mutation { insert_author_one(object: {code: "ba", name: "Ba", books: {data: [{id: 4, title: "Fog"}]}}) { books { title author_by_author_code { name } } } }',
        'mutation { insert_book_one(object: {id: 5, author_code: "zz", title: "Orphan"}) { id } }',
        'mutation { insert_author(objects: [{code: "le", name: "Ursula"}], on_conflict: {constraint: author_pkey, update_columns: [name]}) { affected_rows } }',
        'mutation { insert_review_one(object: {id: 9, book_id: 3, stars: 2, shown: false}) { id } }',
        'mutation { update_book(where: {reviews: {stars: {_eq: 1}}}, _set: {price: 0}) { affected_rows } }',
        'mutation { delete_review(where: {}) { affected_rows returning { id stars } } }',
        "{ book(order_by: {id: asc}) { id title price author_by_author_code { name } reviews { id } } }",
    ],
    "page": ("book", "{title: desc}", "title"),
    "identified": ("book", "title"),
    "write": ['mutation { update_book(where: {}, _set: {title: "%s"}) { affected_rows } }',
              'mutation { insert_author_one(object: {code: "%s", name: "new"}) { code } }',
              'mutation { delete_book(where: {id: {_eq: 4}}) { affected_rows } }'],
    "mark": 'mutation { update_book(where: {}, _set: {title: "%s"}) { affected_rows } }',
    "read": ("{ book(order_by: {id: asc}) { title } }", "book", "title"),
}


def encode(value):
    return base64.urlsafe_b64encode(value).rstrip(b"=")


def token(key, tenant, claimed=None, issuer="i"):
    claims = {"x-hasura-default-role": "member", "x-hasura-allowed-roles": ["member"]}
    if claimed:
        claims["x-hasura-tenant-id"] = claimed
    signed = encode(json.dumps({"alg": "HS256", "typ": "JWT"}).encode()) + b"." + encode(json.dumps({
        "iss": issuer, "aud": "a", "sub": tenant + "-user", "exp": int(time.time()) + 3600,
        "https://hasura.io/jwt/claims": claims}).encode())
    return (signed + b"." + encode(hmac.new(key.encode(), signed, hashlib.sha256).digest())).decode()


def global_id(text):
    return json.loads(base64.urlsafe_b64decode(text[3:] + "=" * (-len(text[3:]) % 4)))


def neutral(value, tenant, key=None):
    """A response with what must differ between tenants checked and set aside."""
    if isinstance(value, dict):
        return {name: neutral(inner, tenant, name) for name, inner in value.items()}
    if isinstance(value, list):
        return [neutral(inner, tenant) for inner in value]
    if key in ("nextCursor", "previousCursor") and value is not None:
        return "cursor"
    if key == "globalId":
        kind, owner, *rest = global_id(value)
        assert owner == tenant, (value, tenant)
        return [kind, "tenant", *rest]
    return value


def run(fixture, db, database_port, admin_password, psql, scope, directory, base, offsets):
    name, isolation = fixture["name"], fixture["isolation"]
    directory = directory / name
    directory.mkdir()

    def write(path, value):
        path = directory / path
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(value if isinstance(value, str) else json.dumps(value))
        return path

    if isolation == "schema":
        psql(f"CREATE DATABASE {name}")
        places = {tenant: (name, tenant) for tenant in TENANTS}
        targets = {"main": name}
        tenants = [{"id": tenant, "target": "main", "epoch": 1, "schema": tenant} for tenant in TENANTS]
    else:
        places = {tenant: (f"{name}_{tenant}", "public") for tenant in TENANTS}
        for database, _ in places.values():
            psql(f"CREATE DATABASE {database}")
        targets = {tenant: database for tenant, (database, _) in places.items()}
        tenants = [{"id": tenant, "target": tenant, "epoch": 1} for tenant in TENANTS]

    def manifest(serves):
        return {"project": name, "isolation": isolation, "serves": serves, "tenants": tenants,
                "members": [{"issuer": "i", "subject": t + "-user", "tenant": t, "roles": ["member"]} for t in TENANTS]}

    where = write("targets.json", {target: {"host": "127.0.0.1", "port": int(database_port), "user": "pggql", "database": database}
                                   for target, database in targets.items()})
    declared = write("tenancy.json", manifest(""))
    write("migrations/0001_init.sql", fixture["ddl"])
    for command in (["setup", declared, where], ["migrate", declared, where, directory / "migrations"]):
        subprocess.run([str(BIN / "pg-gql"), *map(str, command)], check=True, capture_output=True, timeout=60,
                       env={"PATH": os.environ["PATH"], "PGPASSWORD": admin_password})
    for database, schema in places.values():
        psql(f"SET search_path = {schema}; " + fixture["seed"], database)
        # Both runtime users may reach both tenants: a leak would succeed and be
        # seen, rather than be stopped by the database.
        psql(f"""GRANT USAGE ON SCHEMA {schema}, pggql_control TO north_app, south_app;
            GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA {schema} TO north_app, south_app;
            GRANT SELECT ON ALL TABLES IN SCHEMA pggql_control TO north_app, south_app;""", database)

    metadata = write("metadata.json", fixture["metadata"])
    urls, operators = {}, {}
    for tenant in TENANTS:
        listen, management = free_port(), free_port()
        operators[tenant] = "http://127.0.0.1:" + management
        log = directory / f"{tenant}.log"
        with log.open("w") as sink:
            process = subprocess.Popen([str(BIN / "pg-gql-server")], stdout=sink, stderr=sink, env=dict(
                base, PG_GQL_DB_USER=tenant + "_app", PG_GQL_DB_NAME=places[tenant][0], PG_GQL_LISTEN_PORT=listen,
                PG_GQL_METADATA_FILE=str(metadata), PG_GQL_TENANCY_PATH=str(write(f"{tenant}.json", manifest(tenant))),
                PG_GQL_POOL_SIZE="2", PG_GQL_MANAGEMENT_PORT=management))
        scope.callback(process.wait, timeout=10)
        scope.callback(process.terminate)
        urls[tenant] = "http://127.0.0.1:" + listen
        wait(lambda: process.poll() is not None or http_ok(urls[tenant] + "/readyz"), name + " " + tenant)
        assert process.poll() is None, log.read_text()

    def ask(tenant, query, variables=None, user=None, claimed=None, issuer="i"):
        body = {"query": query, **({"variables": variables} if variables else {})}
        keys = {p["issuer"]: p["hs256_key"] for p in json.loads(base["PG_GQL_JWT_PROVIDERS"])}
        signed = token(keys[issuer], user or tenant, claimed, issuer)
        return post(urls[tenant] + "/v1/graphql", body, {"authorization": "Bearer " + signed})

    def rows(tenant):
        database, schema = places[tenant]
        return {table: psql(f"SELECT coalesce(json_agg(t ORDER BY t::text), '[]') FROM {schema}.{table} t", database)
                for table in fixture["tables"]}

    def pool(tenant):
        with urllib.request.urlopen(operators[tenant] + "/metrics", timeout=10) as response:
            text = response.read().decode()
        return {line.split()[0]: float(line.split()[1]) for line in text.splitlines() if line.startswith("pg_gql_db_pool_") and "_bucket" not in line and "wait_seconds" not in line}

    root, order, column = fixture["page"]
    page = f"query($after: String) {{ {root}_page(first: 1, order_by: {order}, after: $after) {{ items {{ {column} globalId }} nextCursor previousCursor }} }}" \
        if fixture["identified"][0] == root else \
        f"query($after: String) {{ {root}_page(first: 1, order_by: {order}, after: $after) {{ items {{ {column} }} nextCursor previousCursor }} }}"
    table, selection = fixture["identified"]

    # The same requests, alternating, on two warm pools.
    offsets(reset=True)
    errors, issued = [], {}
    for round_ in (1, 2):
        for step in fixture["steps"]:
            answers = {tenant: ask(tenant, step) for tenant in TENANTS}
            assert answers["north"]["status"] == answers["south"]["status"], (name, step, answers)
            found = {tenant: neutral(answers[tenant]["body"], tenant) for tenant in TENANTS}
            assert found["north"] == found["south"], (name, step, found)
            errors += [error["extensions"]["code"] for error in found["north"].get("errors", [])]
            assert round_ == 2 or "errors" not in found["north"] or step.startswith("mutation") or "not-a-uuid" in step, (name, step, found)
        walked = {}
        for tenant in TENANTS:
            after, walk = None, []
            while True:
                answer = ask(tenant, page, {"after": after})["body"]
                assert "errors" not in answer, (name, answer)
                found = answer["data"][root + "_page"]
                walk.append(neutral(found, tenant))
                after = found["nextCursor"]
                if after is None:
                    break
                issued[tenant] = after
            walked[tenant] = walk
        assert walked["north"] == walked["south"] and len(walked["north"]) > 1, (name, walked)
    identifiers = {}
    for tenant in TENANTS:
        answer = ask(tenant, f"{{ {table} {{ globalId {selection} }} }}")["body"]
        assert answer["data"][table], (name, answer)
        identifiers[tenant] = sorted(answer["data"][table], key=lambda row: json.dumps(neutral(row, tenant)))[0]
        again = ask(tenant, f'{{ {table}_by_global_id(globalId: "{identifiers[tenant]["globalId"]}") {{ globalId {selection} }} }}')["body"]
        assert again["data"][table + "_by_global_id"] == identifiers[tenant], (name, again)
    statements = {tenant: offsets(tenant) for tenant in TENANTS}
    assert statements["north"] and statements["north"] == statements["south"], (name, next(
        ((a, b) for a, b in zip(statements["north"], statements["south"]) if a != b), (len(statements["north"]), len(statements["south"]))))
    assert rows("north") == rows("south"), (name, rows("north"), rows("south"))
    state = {tenant: pool(tenant) for tenant in TENANTS}
    assert state["north"] == state["south"] and state["north"]["pg_gql_db_pool_reserved"] == 0, (name, state)

    # Nothing signed for one tenant, or issued to it, is good at the other.
    before = {tenant: rows(tenant) for tenant in TENANTS}
    for tenant, other in (("north", "south"), ("south", "north")):
        write_ = fixture["write"][0] % "stolen"
        # The same subject from another issuer the server trusts is someone else.
        for answer in (ask(other, write_, user=tenant), ask(tenant, write_, claimed=other), ask(tenant, write_, issuer="j")):
            assert answer["status"] == 403 and "tenant_denied" in json.dumps(answer["body"]), (name, answer)
        wrong = ask(other, page, {"after": issued[tenant]})["body"]
        assert wrong["errors"][0]["extensions"]["code"] == "invalid-cursor", (name, wrong)
        foreign = ask(other, f'{{ {table}_by_global_id(globalId: "{identifiers[tenant]["globalId"]}") {{ {selection} }} }}')["body"]
        assert foreign["errors"][0]["extensions"]["code"] == "invalid-global-id", (name, foreign)
    assert {tenant: rows(tenant) for tenant in TENANTS} == before, name

    # One tenant writes; the other's rows do not move.
    for tenant, other in (("north", "south"), ("south", "north")):
        kept, mine = rows(other), rows(tenant)
        for statement in fixture["write"]:
            answer = ask(tenant, statement % (tenant + "-only") if "%s" in statement else statement)["body"]
            assert "errors" not in answer, (name, statement, answer)
        assert rows(other) == kept and rows(tenant) != mine, (name, tenant)

    # Interleaved reads and writes on two-connection pools stay apart.
    query, field, shown = fixture["read"]
    for tenant in TENANTS:
        assert "errors" not in ask(tenant, fixture["mark"] % (tenant + "-mark"))["body"]

    def hammer(index):
        tenant = TENANTS[index % 2]
        if index % 7 == 0:
            answer = ask(tenant, fixture["mark"] % (tenant + "-mark"))["body"]
            assert "errors" not in answer, (name, answer)
        else:
            answer = ask(tenant, query)["body"]
            values = {row[shown] for row in answer["data"][field]}
            assert values == {tenant + "-mark"}, (name, tenant, values)

    with ThreadPoolExecutor(max_workers=8) as workers:
        list(workers.map(hammer, range(400)))
    state = {tenant: pool(tenant) for tenant in TENANTS}
    assert all(s["pg_gql_db_pool_reserved"] == 0 and s["pg_gql_db_pool_waiting"] == 0 for s in state.values()), (name, state)
    return len(fixture["steps"]), sorted(set(errors)), len(statements["north"])


def main():
    password, app_password = secrets.token_hex(24), secrets.token_hex(24)
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        db = docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD=" + password,
                    POSTGRES, "-c", "log_statement=all", "-c", "log_line_prefix=%u|")
        scope.callback(docker, "rm", "-f", "-v", db)
        wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0, "PostgreSQL")
        database_port = port(db, 5432)

        def psql(sql, database="pggql"):
            done = subprocess.run(["docker", "exec", "-i", db, "psql", "-q", "-t", "-A", "-v", "ON_ERROR_STOP=1", "-h", "127.0.0.1",
                                   "-U", "pggql", "-d", database], input=sql, capture_output=True, text=True, timeout=60)
            assert done.returncode == 0, (sql, done.stderr)
            return done.stdout.strip()

        for tenant in TENANTS:
            psql(f"CREATE ROLE {tenant}_app LOGIN PASSWORD '{app_password}'")

        def logged():
            done = subprocess.run(["docker", "logs", db], capture_output=True, text=True, check=True, timeout=60)
            # The server logs to stderr alone; mixing streams would break offsets.
            return done.stderr.splitlines()

        start = [0]

        def offsets(tenant=None, reset=False):
            """The statements a tenant's runtime user has run since the reset."""
            if reset:
                psql("SELECT 'isolation-mark'")
                start[0] = len(logged())
                return
            found, mine = [], False
            for line in logged()[start[0]:]:
                if line.startswith("\t"):
                    if mine:
                        found[-1] += "\n" + line
                    continue
                user, _, rest = line.partition("|")
                mine = user == tenant + "_app"
                if mine:
                    # Names of the tenant, and per-request trace IDs, set aside.
                    text = re.sub(r"\b(north|south)(_app|-user|_library|_tasks|_shop)?\b", "tenant", rest)
                    found.append(re.sub(r"[0-9a-f]{32}|[0-9a-f]{16}", "id", text))
            return found

        base = {"PG_GQL_DB_PORT": database_port, "PG_GQL_DB_PASSWORD": app_password, "PG_GQL_ADMIN_SECRET": secrets.token_hex(32),
                "PG_GQL_LISTEN_HOST": "127.0.0.1", "PG_GQL_CURSOR_KEYS": "k" * 40,
                "PG_GQL_JWT_PROVIDERS": json.dumps([{"issuer": i, "audience": "a", "hs256_key": secrets.token_hex(32)}
                                                    for i in ("i", "j")])}
        for fixture in (SHOP, TASKS, LIBRARY):
            with contextlib.ExitStack() as servers:
                steps, errors, statements = run(fixture, db, database_port, password, psql, servers, directory, base, offsets)
            print(f"{fixture['name']} ({fixture['isolation']}): {steps} requests twice, errors {errors}, {statements} statements alike")
    print("tenant isolation passed")


if __name__ == "__main__":
    main()
