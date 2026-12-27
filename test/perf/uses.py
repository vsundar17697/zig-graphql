"""Loads for uses the README recommends that photos.py and places.py do not cover:
documents found by meaning, words and spelling, over REST and from the cache, and
an application whose tenants share tables. compare.py runs them, build against
build. Run alone, it only checks that each answers what SQL by hand does.

    zig build && python3 test/perf/uses.py
"""
import base64
import hashlib
import hmac
import json
from pathlib import Path
import random
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
for place in ("test", "test/perf", "test/replay", "test/operations"):
    sys.path.insert(0, str(ROOT / place))
import baseline  # noqa: E402
import replay  # noqa: E402
from shared_cache_e2e import REDIS  # noqa: E402

PGVECTOR = "pgvector/pgvector@sha256:e6d8e5e37ceb25639628e11ca011b90ff6f2b7beb9c2698b2575f3b0038a4c30"
DOCUMENTS, SIZE, WORDS, OWNERS = 20000, 128, 2000, 500
TENANTS, TASKS = 200, 500


def person(session):
    """What a role's rule leaves of `document`, in SQL: the open ones, and one's own."""
    return f"(open OR owner = '{session}')"


class Documents:
    """`document`, a tenth of it hidden from all but its owner."""
    title, image, fastest = "documents", PGVECTOR, ()
    seed = f"""
CREATE EXTENSION vector; CREATE EXTENSION pg_trgm;
CREATE TABLE document (id int PRIMARY KEY, owner text NOT NULL, open boolean NOT NULL, title text NOT NULL,
  words tsvector NOT NULL, embedding vector({SIZE}) NOT NULL);
SELECT setseed(0.5);
INSERT INTO document SELECT n, 'p' || 1 + n % {OWNERS}, n % 10 <> 0, substr(md5(n::text), 1, 8) || ' ' || substr(md5((-n)::text), 1, 8),
  (SELECT to_tsvector('simple', string_agg('term' || (random() * {WORDS})::int, ' ')) FROM generate_series(1, 12 + n * 0)),
  (SELECT array_agg(random() - 0.5) FROM generate_series(1, {SIZE} + n * 0))::vector FROM generate_series(1, {DOCUMENTS}) n;
CREATE INDEX ON document USING hnsw (embedding vector_cosine_ops);
CREATE INDEX ON document USING gin (words);
CREATE INDEX ON document USING gin (title gin_trgm_ops);
VACUUM ANALYZE;
"""
    described = {"version": 1, "tables": ["document"], "extensions": [{"name": "vector"}, {"name": "text_search"}, {"name": "pg_trgm"}],
                 "endpoints": [{"name": "document", "method": "GET", "path": "/api/v1/document/{id}",
                                "query": "query($id: Int!) { document(where: {id: {_eq: $id}}) { id title open } }"}],
                 "roles": [{"name": "user", "select": [{"collection": "document", "columns": ["id", "owner", "open", "title", "words", "embedding"],
                                                        "predicate": {"_or": [{"open": {"_eq": True}}, {"owner": {"_eq": {"session": "x-hasura-user-id"}}}]}}]}]}
    alike = lambda r: [round(r.random() - 0.5, 4) for _ in range(SIZE)]
    misspelt = lambda r: (lambda n: hashlib.md5(str(n).encode()).hexdigest()[:7] + "x " + hashlib.md5(str(-n).encode()).hexdigest()[:8])(r.randrange(1, DOCUMENTS))
    # title: (document, or None for the endpoint; the variable; SQL for the same rows)
    loads = {
        "Most alike 10": ("query($v: vector!) { document(order_by: {embedding_distance: {to: $v}}, limit: 10) { id title embedding_distance(to: $v) } }",
                          alike, lambda me, v: f"SELECT id FROM document WHERE {person(me)} ORDER BY embedding <=> '{v}' LIMIT 10"),
        "Search by words": ("query($v: String!) { document(where: {words_matches: $v}, order_by: [{words_rank: {query: $v}}, {id: asc}], limit: 20) { id title } }",
                            lambda r: f"term{r.randrange(1, WORDS)}",
                            lambda me, v: f"SELECT id FROM document, websearch_to_tsquery('english', '{v}') q WHERE words @@ q AND {person(me)} ORDER BY ts_rank(words, q) DESC, id LIMIT 20"),
        "Search by spelling": ("query($v: String!) { document(where: {title_similar: $v}, order_by: [{title_similarity: {to: $v}}, {id: asc}], limit: 10) { id title } }",
                               misspelt, lambda me, v: f"SELECT id FROM document WHERE title % '{v}' AND {person(me)} ORDER BY similarity(title, '{v}') DESC, id LIMIT 10"),
        "Over REST": (None, lambda r: r.randrange(1, DOCUMENTS), lambda me, v: f"SELECT id FROM document WHERE id = {v} AND {person(me)}"),
        "Cached, from memory": ("query($v: Int!) @cached(ttl: 300) { document(where: {id: {_gt: $v}}, order_by: {id: asc}, limit: 20) { id title } }",
                                lambda r: r.randrange(1, 4) * 100, lambda me, v: f"SELECT id FROM document WHERE id > {v} AND {person(me)} ORDER BY id LIMIT 20"),
        "Cached, first asked": ("query($v: Int!) @cached(ttl: 300) { document(where: {id: {_gt: $v}}, order_by: {id: asc}, limit: 20) { id title } }",
                                lambda r: r.randrange(1000, DOCUMENTS), lambda me, v: f"SELECT id FROM document WHERE id > {v} AND {person(me)} ORDER BY id LIMIT 20"),
    }

    @staticmethod
    def environment(scope, key):
        cache = replay.docker("run", "-d", "-p", "127.0.0.1::6379", REDIS, "redis-server", "--save", "", "--maxmemory", "64mb", "--maxmemory-policy", "allkeys-lru")
        scope.callback(replay.docker, "rm", "-f", "-v", cache)
        replay.wait(lambda: "Ready to accept" in replay.docker("logs", cache), "Redis")
        return {"PG_GQL_REDIS_URL": f"redis://127.0.0.1:{replay.port(cache, 6379)}", "PG_GQL_REDIS_KEY": key}

    @staticmethod
    def who(rng, title):
        # Three people share what is kept in memory.
        return f"p{rng.randrange(1, 4 if title == 'Cached, from memory' else OWNERS + 1)}"


def mine(me):
    """A person's tenant, as the membership table has it."""
    return f"t{1 + int(me[1:]) % TENANTS}"


class Tenants:
    """Tasks of 200 tenants in the same tables, asked by their members' tokens."""
    title, image, fastest = "tenants", replay.POSTGRES, ()
    seed = f"""
CREATE TABLE org (id text PRIMARY KEY, name text NOT NULL);
CREATE TABLE membership (subject text, tenant_id text REFERENCES org, role text NOT NULL, PRIMARY KEY (subject, tenant_id));
CREATE TABLE project (tenant_id text REFERENCES org, id int, name text NOT NULL, PRIMARY KEY (tenant_id, id));
CREATE TABLE task (tenant_id text, id int, project_id int NOT NULL, title text NOT NULL, done boolean NOT NULL, points int NOT NULL,
  PRIMARY KEY (tenant_id, id), FOREIGN KEY (tenant_id, project_id) REFERENCES project);
CREATE TABLE note (tenant_id text, id int, task_id int NOT NULL, body text NOT NULL, PRIMARY KEY (tenant_id, id), FOREIGN KEY (tenant_id, task_id) REFERENCES task);
INSERT INTO org SELECT 't' || n, 'Org ' || n FROM generate_series(1, {TENANTS}) n;
INSERT INTO membership SELECT 'p' || n, 't' || 1 + n % {TENANTS}, 'member' FROM generate_series(1, {TENANTS} * 10) n;
INSERT INTO project SELECT 't' || t, n, 'Project ' || n FROM generate_series(1, {TENANTS}) t, generate_series(1, 10) n;
INSERT INTO task SELECT 't' || t, n, 1 + n % 10, 'Task ' || n || ' of ' || t, n % 3 = 0, n % 8 FROM generate_series(1, {TENANTS}) t, generate_series(1, {TASKS}) n;
INSERT INTO note SELECT 't' || t, n, 1 + n % {TASKS}, 'Note ' || n FROM generate_series(1, {TENANTS}) t, generate_series(1, {TASKS} * 3) n;
CREATE INDEX ON note (tenant_id, task_id);
VACUUM ANALYZE;
"""
    both = lambda column: [{"source": "tenant_id", "target": "tenant_id"}, {"source": column[0], "target": column[1]}]
    described = {"version": 1, "tables": ["task", "project", "note"], "relationships": [
        {"source": "task", "name": "within", "target": "project", "kind": "object", "columns": both(("project_id", "id"))},
        {"source": "task", "name": "remarks", "target": "note", "kind": "array", "columns": both(("id", "task_id"))}],
        "roles": [{"name": "member", "select": [
            {"collection": "task", "columns": ["id", "project_id", "title", "done", "points"], "predicate": {}, "allow_aggregates": True,
             "relationships": ["within", "remarks"], "update_columns": ["done"]},
            {"collection": "project", "columns": ["id", "name"], "predicate": {}}, {"collection": "note", "columns": ["id", "task_id", "body"], "predicate": {}}]}]}
    project = {"project": "tasks", "isolation": "shared", "shared": {"target": "main", "epoch": 1, "column": "tenant_id"},
               "registered": {"issuer": "i", "table": "membership", "column": "subject", "tenant": "tenant_id", "role": "role", "roles": ["member"]}}
    one = lambda r: r.randrange(1, TASKS + 1)
    loads = {
        "A tenant's open tasks": ("query($v: Int!) { task(where: {done: {_eq: false}, id: {_gt: $v}}, order_by: {id: asc}, limit: 20) { id title within { name } } }",
                                  lambda r: r.randrange(1, TASKS // 2), lambda me, v: f"SELECT id FROM task WHERE tenant_id = '{mine(me)}' AND NOT done AND id > {v} ORDER BY id LIMIT 20"),
        "A tenant's task, its notes": ("query($v: Int!) { task(where: {id: {_eq: $v}}) { id title remarks(order_by: {id: asc}) { id body } } }",
                                       one, lambda me, v: f"SELECT id FROM task WHERE tenant_id = '{mine(me)}' AND id = {v}"),
        "A tenant's totals": ("query($v: Int!) { task_aggregate(where: {project_id: {_eq: $v}}) { aggregate { count sum { points } } } }",
                              lambda r: r.randrange(1, 11), lambda me, v: f"SELECT count(*) FROM task WHERE tenant_id = '{mine(me)}' AND project_id = {v}"),
        "A tenant's task, changed": ("mutation($v: Int!) { update_task(where: {id: {_eq: $v}}, _set: {done: true}) { returning { id } } }",
                                     one, lambda me, v: f"SELECT id FROM task WHERE tenant_id = '{mine(me)}' AND id = {v}"),
    }

    @staticmethod
    def environment(scope, key):
        return {"PG_GQL_JWT_PROVIDERS": json.dumps([{"issuer": "i", "audience": "a", "hs256_key": key}])}

    @staticmethod
    def who(rng, title):
        return f"p{rng.randrange(1, TENANTS * 10 + 1)}"


def signed(key, user, role="member"):
    encode = lambda value: base64.urlsafe_b64encode(value).rstrip(b"=")
    text = encode(b'{"alg":"HS256"}') + b"." + encode(json.dumps({"iss": "i", "aud": "a", "sub": user, "exp": int(time.time()) + 7200, "https://hasura.io/jwt/claims": {
        "x-hasura-default-role": role, "x-hasura-allowed-roles": [role], "x-hasura-user-id": user}}).encode())
    return (text + b"." + encode(hmac.new(key.encode(), text, hashlib.sha256).digest())).decode()


PLAIN = baseline.Client


def client(uses):
    """A connection that asks as somebody else each time."""
    class Asks(PLAIN):
        load = None

        def __init__(self, port, headers):
            super().__init__(port, dict(headers))
            self.key, self.tokens = headers["x-hasura-admin-secret"], {}

        def asked(self, seed):
            rng = random.Random(seed)
            return uses.who(rng, self.load), uses.loads[self.load][1](rng)

        def request(self, seed):
            me, value = self.asked(seed)
            if uses is Tenants:
                if me not in self.tokens:
                    self.tokens[me] = "Bearer " + signed(self.key, me)
                self.headers = {"Content-Type": "application/json", "authorization": self.tokens[me]}
            else:
                self.headers["x-hasura-user-id"] = me
            document = uses.loads[self.load][0]
            if document is None:
                return super().request(None, "GET", f"/api/v1/document/{value}")
            return super().request(json.dumps({"query": document, "variables": {"v": value}}).encode())
    return Asks


def rows(answer):
    """The ids of an answer, or its count."""
    if isinstance(answer, dict) and "data" in answer:
        answer, = answer["data"].values()
    if isinstance(answer, dict):
        if "aggregate" in answer:
            return [answer["aggregate"]["count"]]
        answer = answer["returning"]
    return [row["id"] for row in answer]


def check(uses, psql, asks, title):
    """What is about to be timed is the right answer, for a few people."""
    type(asks).load = title
    some = 0
    for seed in range(12):
        me, value = asks.asked(seed)
        expected = [int(line) for line in psql(uses.loads[title][2](me, value)).split()]
        found = rows(json.loads(asks.request(seed)))
        assert found == expected, (title, seed, found, expected)
        some += bool(expected)
    assert some >= 6, (title, "asks for next to nothing")


for uses in (Documents, Tenants):
    uses.client = client(uses)
    uses.check = staticmethod(lambda psql, asks, title, uses=uses: check(uses, psql, asks, title))


def main():
    import compare
    import tempfile
    for uses in (Documents, Tenants):
        with compare.contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
            database, psql, key = compare.database(scope, uses)
            side = compare.Side(scope, "head", ROOT, uses, directory, database, key, psql)
            for title in uses.loads:
                uses.check(lambda sql: psql("head", sql), side.client, title)
                print(title, side.ask(title, 200, 7), flush=True)


if __name__ == "__main__":
    main()
