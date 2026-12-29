"""pg-gql's imported remote schemas beside v2's, against one service.

The service is a second pg-gql behind a proxy which records what each engine
sends it. It answers as its administrator, so what a role may use is decided by
the engine under test alone."""

import json
import subprocess
import sys
import tempfile
import threading
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
import replay  # noqa: E402

replay.FLAGS["HASURA_GRAPHQL_ENABLE_REMOTE_SCHEMA_PERMISSIONS"] = "true"

SEED = """CREATE TABLE todo (id serial PRIMARY KEY, title text NOT NULL);
INSERT INTO todo (title) VALUES ('t');
CREATE TABLE author (id int PRIMARY KEY, name text NOT NULL);
INSERT INTO author VALUES (1, 'ada'), (2, 'bel');"""

SENT = []
SERVICE = {}


class Proxy(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        body = self.rfile.read(int(self.headers["content-length"]))
        _, engine, remote = self.path.split("/")
        SENT.append((engine, remote, {k.lower(): v for k, v in self.headers.items()}, json.loads(body)))
        request = urllib.request.Request(SERVICE["url"], body, {
            "content-type": "application/json", "x-hasura-admin-secret": SERVICE["key"]})
        try:
            with urllib.request.urlopen(request, timeout=20) as response:
                data, status = response.read(), response.status
        except urllib.error.HTTPError as response:
            data, status = response.read(), response.code
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


PX_USER = """schema { query: query_root }
type query_root { author_by_pk(id: Int! @preset(value: "x-hasura-user-id")): author }
type author { id: Int! name: String! }"""
BY_ID = """schema { query: query_root }
type query_root { author_by_pk(id: Int!): author }
type author { id: Int! }"""

# Input fields preset: filled into every object of their type that is sent, and
# where every field of a type is preset, arguments of it are always sent.
FILLED = """schema { query: query_root mutation: mutation_root }
type query_root { author(where: author_bool_exp): [author!]! }
type mutation_root { update_author_by_pk(pk_columns: author_pk_columns_input!, _set: author_set_input): author }
type author { id: Int! name: String! }
input author_bool_exp { id: Int_comparison_exp name: String_comparison_exp @preset(value: {_neq: "ada"}) _or: [author_bool_exp!] }
input Int_comparison_exp { _eq: Int }
input String_comparison_exp { _neq: String }
input author_pk_columns_input { id: Int! @preset(value: "x-hasura-user-id") }
input author_set_input { name: String @preset(value: "bel") }"""

REMOTES = [
    ("plain", None, False, {"filled": FILLED}),
    ("ns", {"root_fields_namespace": "ns", "type_names": {"prefix": "Ns_"}}, False, {"other": BY_ID}),
    ("px", {"type_names": {"prefix": "Px_"}, "field_names": [
        {"parent_type": "query_root", "prefix": "px_"}, {"parent_type": "mutation_root", "prefix": "px_"},
        {"parent_type": "subscription_root", "prefix": "px_"}]},
     True, {"user": PX_USER, "again": PX_USER, "other": BY_ID}),
    # Fields of the service's own types renamed, not its root fields alone.
    ("ren", {"type_names": {"prefix": "R_"}, "field_names": [
        {"parent_type": "query_root", "prefix": "r_"}, {"parent_type": "mutation_root", "prefix": "r_"},
        {"parent_type": "subscription_root", "prefix": "r_"},
        {"parent_type": "author", "mapping": {"name": "title"}},
        {"parent_type": "author_mutation_response", "prefix": "the_"}]},
     False, {"renamed": """schema { query: query_root }
type query_root { author_by_pk(id: Int!): author }
type author { id: Int! name: String! }"""}),
]
# `both` and `alike` are given by the parents that agree.
INHERITED = {"both": ["user", "other"], "alike": ["user", "again"]}


def imported(admin, environment, port):
    SERVICE["key"] = environment["PG_GQL_ADMIN_SECRET"]
    with tempfile.TemporaryDirectory() as directory:
        directory = Path(directory)
        service = directory / "service.json"
        service.write_text(json.dumps({"version": 1, "tables": ["author"]}))
        chosen = replay.free_port()
        SERVICE["process"] = subprocess.Popen(
            [ROOT / "zig-out/bin/pg-gql-server"], stderr=subprocess.DEVNULL,
            env=dict(environment, PG_GQL_METADATA_FILE=str(service), PG_GQL_LISTEN_HOST="127.0.0.1",
                     PG_GQL_LISTEN_PORT=chosen))
        SERVICE["url"] = f"http://127.0.0.1:{chosen}/v1/graphql"
        replay.wait(lambda: replay.http_ok(f"http://127.0.0.1:{chosen}/readyz"), "remote service")

        admin({"type": "pg_track_table", "args": {"source": "default", "table": "todo"}})
        for name, custom, forwards, permissions in REMOTES:
            definition = {"url": f"http://host.docker.internal:{port}/hge/{name}",
                          "forward_client_headers": forwards,
                          "headers": [{"name": "x-hasura-admin-secret", "value": SERVICE["key"]}]}
            if custom:
                definition["customization"] = custom
            admin({"type": "add_remote_schema", "args": {"name": name, "definition": definition}})
            for role, schema in permissions.items():
                admin({"type": "add_remote_schema_permissions",
                       "args": {"remote_schema": name, "role": role, "definition": {"schema": schema}}})
        for role, parents in INHERITED.items():
            admin({"type": "add_inherited_role", "args": {"role_name": role, "role_set": parents}})

        exported = admin({"type": "export_metadata", "args": {}})
        exported = json.loads(json.dumps(exported).replace(f"host.docker.internal:{port}/hge/",
                                                           f"127.0.0.1:{port}/zig/"))
        source, snapshot, native, sdls = (directory / n for n in ("export.json", "catalog.json", "native.json", "sdl"))
        source.write_text(json.dumps(exported.get("metadata", exported)))
        cli = ROOT / "zig-out/bin/pg-gql"

        def run(*args, **options):
            done = subprocess.run(args, capture_output=True, text=True, timeout=60, **options)
            assert done.returncode == 0, done.stdout + done.stderr

        # Without the services' schemas nothing is written.
        run(ROOT / "zig-out/bin/pg-gql-server", env=dict(environment, PG_GQL_EXPORT_SCHEMA_FILE=str(snapshot)))
        bare = subprocess.run([cli, "import", source, snapshot, native], capture_output=True, text=True, timeout=60)
        assert bare.returncode == 2 and not native.exists() and "--remote-sdls" in bare.stdout, bare.stdout
        run(cli, "remote-sdls", source, sdls)
        run(cli, "import", source, snapshot, native, "--remote-sdls", sdls)
        metadata = json.loads(native.read_text())
    SENT.clear()
    return metadata


def case(name, query, role=None, variables=None, **session):
    headers = {"x-hasura-" + key.replace("_", "-"): value for key, value in session.items()}
    if role:
        headers["x-hasura-role"] = role
    out = {"name": name, "query": query, "headers": headers}
    if variables is not None:
        out["variables"] = variables
    return out


ROOTS = '{ q: __type(name: "query_root") { fields { name args { name } type { kind name ofType { kind name } } } } }'
CASES = [
    case("plain", "query($id: Int!) { a: author_by_pk(id: $id) { __typename ...n } author(order_by: {id: desc}, "
         "limit: 1) { id } todo { title } } fragment n on author { name }", variables={"id": 1}),
    case("namespace", "{ one: ns { __typename x: author_by_pk(id: 2) { __typename name } } two: ns { author(limit: 1, "
         "order_by: {id: asc}) { id } } __typename }"),
    case("namespace fragment", "{ ns { ...inside } } fragment inside on nsquery_root { author_by_pk(id: 1) { name } }"),
    case("prefixed", "{ px_author_by_pk(id: 2) { __typename name } }"),
    case("write", 'mutation { px_update_author_by_pk(pk_columns: {id: 2}, _set: {name: "bel"}) { __typename name } }'),
    case("namespaced write", 'mutation { ns { update_author_by_pk(pk_columns: {id: 1}, _set: {name: "ada"}) { id } } }'),
    case("preset", "{ px_author_by_pk { id name } }", "user", user_id="2", other="o"),
    case("inherited, agreeing", "{ px_author_by_pk { id } }", "alike", user_id="1"),
    case("inherited, only one has it", "{ ns { author_by_pk(id: 1) { id } } }", "both"),
    case("input omitted", "{ author { id } }", "filled", user_id="2"),
    case("input empty", "{ author(where: {}) { id } }", "filled", user_id="2"),
    case("input nested", "{ author(where: {_or: [{id: {_eq: 1}}, {id: {_eq: 2}}]}) { id } }", "filled", user_id="2"),
    case("input one for a list", "{ author(where: {_or: {}}) { id } }", "filled", user_id="2"),
    case("input variable", "query($w: author_bool_exp) { author(where: $w) { id } }", "filled",
         variables={"w": {"_or": [{"id": {"_eq": 1}}, {}]}}, user_id="2"),
    case("input variable absent", "query($w: author_bool_exp) { author(where: $w) { id } }", "filled",
         variables={}, user_id="2"),
    case("wholly preset arguments", "mutation { update_author_by_pk { id name } }", "filled", user_id="2"),
    case("renamed field", "{ r_author_by_pk(id: 1) { __typename id title } }"),
    case("renamed field aliased", "{ r_author_by_pk(id: 1) { name: title t: title } }"),
    case("renamed field in a fragment", "{ r_author(order_by: {id: asc}) { ...f } } fragment f on R_author { title }"),
    case("renamed under a write", 'mutation { r_update_author(where: {id: {_eq: 2}}, _set: {name: "bel"}) '
         "{ the_affected_rows the_returning { title } } }"),
    case("renamed for a role", "{ r_author_by_pk(id: 2) { title } }", "renamed"),
    case("granted", "{ px_author_by_pk(id: 1) { id } ns { author_by_pk(id: 2) { id } } }", "other"),
]
REFUSED = [
    case("no claim", "{ px_author_by_pk { id } }", "user"),
    case("preset argument", "{ px_author_by_pk(id: 1) { id } }", "user", user_id="2"),
    case("ungranted field", "{ author { id } }", "user", user_id="2"),
    case("ungranted column", "{ px_author_by_pk(id: 1) { name } }", "other"),
    case("ungranted mutation", "mutation { ns { update_author_by_pk(pk_columns: {id: 1}) { id } } }", "other"),
    case("inherited, disagreeing", "{ px_author_by_pk(id: 1) { id } }", "both", user_id="1"),
    case("input preset field", '{ author(where: {name: {_neq: "x"}}) { id } }', "filled", user_id="2"),
    case("input preset field by variable", "query($w: author_bool_exp) { author(where: $w) { id } }", "filled",
         variables={"w": {"name": {"_neq": "x"}}}, user_id="2"),
    case("wholly preset argument given", "mutation { update_author_by_pk(pk_columns: {id: 1}) { id } }", "filled", user_id="2"),
    case("name before renaming", "{ r_author_by_pk(id: 1) { name } }"),
    case("nobody", "{ ns { author_by_pk(id: 1) { id } } }", "guest"),
]
SHAPES = [case("roots " + (role or "admin"), ROOTS, role, user_id="1")
          for role in (None, "user", "other", "both", "alike", "filled", "renamed")]
# The service's own answers where it has nothing to give. It names what it was
# sent, which is a variable from both only where the caller wrote one.
FAILED = [case("service error", "query ($n: Int) { author(limit: $n) { id } }", variables={"n": -1}),
          case("service error beside a row", "query ($n: Int) { author(limit: $n) { id } todo { title } }", variables={"n": -1}),
          case("no row", "{ author_by_pk(id: 9) { id } todo { title } }"),
          case("no row, namespaced", "{ ns { author_by_pk(id: 9) { id } } }")]
TYPES = case("types", '{ ren: __type(name: "R_author") { fields { name } } ns: __type(name: "Ns_author") { fields { name } } px: __type(name: "Px_author") '
             '{ fields { name } } space: __type(name: "nsquery_root") { fields { name } } }')


# What v2 adds of its own where client headers are forwarded.
EXTRA = ("x-hasura-admin-secret", "x-forwarded-host", "x-forwarded-user-agent", "x-request-id")


def calls(spec):
    """Which services each engine asked for one case, and as whom. v2 asks once
    for each root field, pg-gql once for each service, so repeats are not told."""
    return {engine: sorted({(remote, json.dumps({k: v for k, v in headers.items()
                                                 if k.startswith("x-") and k not in EXTRA}, sort_keys=True))
                            for sender, remote, headers, _ in spec if sender == engine})
            for engine in ("hge", "zig")}


def roots(body):
    """The remote root fields a caller is shown. v2 sorts their arguments."""
    return {f["name"]: dict(f, args=sorted(a["name"] for a in f["args"]))
            for f in body["data"]["q"]["fields"] if f["name"].startswith(("px_", "ns", "author", "r_"))}


def main():
    server = ThreadingHTTPServer(("0.0.0.0" if sys.platform == "linux" else "127.0.0.1", 0), Proxy)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    port = server.server_address[1]
    marks, post = {}, replay.post
    every = CASES + REFUSED + SHAPES + [TYPES] + FAILED
    names = iter([spec["name"] for spec in every for _ in (0, 1)])

    def recorded(url, body, headers, *args, **options):
        start = len(SENT)
        answered = post(url, body, headers, *args, **options)
        if url.endswith("/v1/graphql") and "query" in body and body["query"] in queries:
            marks.setdefault(next(names), []).extend(SENT[start:])
        return answered

    queries = {spec["query"] for spec in every}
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
    for spec in CASES + REFUSED + FAILED + [TYPES]:
        old, new = (observed[spec["name"]][e]["body"] for e in ("hasura", "zig"))
        if spec in REFUSED:
            agree = bool(old.get("errors")) and bool(new.get("errors")) and not old.get("data") and not new.get("data")
        elif spec in FAILED:
            agree = old == new
        else:
            agree = old == new and "errors" not in new
        sent = calls(marks.get(spec["name"], []))
        if not agree or sent["hge"] != sent["zig"] or (spec in REFUSED and sent["zig"]):
            failed.append(spec["name"])
            print(spec["name"], old, new, sent["hge"], sent["zig"], sep="\n  ")
    for spec in SHAPES:
        old, new = (roots(observed[spec["name"]][e]["body"]) for e in ("hasura", "zig"))
        if old != new:
            failed.append(spec["name"])
            print(spec["name"], old, new, sep="\n  ")
    assert not failed, failed
    print(f"ok: {len(CASES)} answered, {len(REFUSED)} refused and {len(FAILED)} failing as v2 does, "
          f"{len(SHAPES) + 1} shapes")


if __name__ == "__main__":
    main()
