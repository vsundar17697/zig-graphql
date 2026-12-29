"""One project standard (G2.12): the same declaration is accepted or refused,
in the same words, by the CLI, server startup, live activation and the C
library; no transport or setting is a way round it. Run `zig build` first."""
import contextlib
import ctypes
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
sys.path.insert(0, str(ROOT / "test"))
from replay import POSTGRES, docker, free_port, http_ok, port, post, wait  # noqa: E402
from bind import bind  # noqa: E402

BIN = ROOT / "zig-out/bin"
LIBRARY = ROOT / "zig-out/lib" / ("libpg_gql.dylib" if sys.platform == "darwin" else "libpg_gql.so")

GRANT = {"collection": "todo", "columns": ["id", "title"]}
GOOD = {"version": 1, "tables": ["todo"], "roles": [{"name": "user", "select": [GRANT]}]}


def with_grant(**changes):
    return json.dumps(dict(GOOD, roles=[{"name": "user", "select": [dict(GRANT, **changes)]}]))


# Each with the error's name, and what is wrong and where, where that is said.
REFUSED = {
    "unknown key": (json.dumps(dict(GOOD, allow_unscoped_writes=True)), "UnknownField", "there is no such key", "$.allow_unscoped_writes"),
    "unknown key in a grant": (with_grant(filter={}), "UnknownField", "there is no such key", "$.roles[0].select[0].filter"),
    "a key that was removed": (with_grant(row_filter={"id": 1}), "UnknownField",
                               "it was removed: write {\"column\": {\"_eq\": value}} in 'predicate' instead, or nothing if it is empty",
                               "$.roles[0].select[0].row_filter"),
    "duplicate key": ('{"version":1,"tables":["todo"],"roles":[],"roles":[]}', "DuplicateField", "the key is given twice", "$.roles"),
    "another format": (json.dumps(dict(GOOD, version=2)), "UnsupportedMetadataVersion",
                       "the version must be 1; `pg-gql import` turns metadata of Hasura into it", "$.version"),
    "wildcard grant": (with_grant(columns=["*"]), "InvalidGrant", "'todo' has no column '*'", "$.roles.user.todo.columns.*"),
    "write without a scope": (with_grant(update_columns=["title"]), "InvalidGrant",
                              "nothing says which rows the role writes: add 'update_filter', or a 'predicate' for all it does, which may be {}",
                              "$.roles.user.todo"),
    "an operator its column has not": (with_grant(predicate={"_or": [{"id": {"_gt": 1}}, {"id": {"_like": "1%"}}]}), "InvalidGrant",
                                       "'_like' does not compare Int", "$.roles.user.todo.predicate._or[1].id._like"),
    "the server's own table": (json.dumps(dict(GOOD, tables=["pggql_control.project"], roles=[])), "ReservedSchema",
                               "'pggql_control.project' is this engine's own", "$.tables"),
}


def main():
    clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        key = secrets.token_hex(32)
        db = subprocess.run(["docker", "run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                             "-e", "POSTGRES_PASSWORD", POSTGRES], env=dict(os.environ, POSTGRES_PASSWORD=key),
                            check=True, capture_output=True, text=True).stdout.strip()
        scope.callback(docker, "rm", "-f", "-v", db)
        wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]).returncode == 0, "PostgreSQL")
        database_port = port(db, 5432)
        subprocess.run(["docker", "exec", db, "sh", "-c", "createdb -U pggql unset && psql -q -v ON_ERROR_STOP=1 -U pggql -c 'CREATE TABLE todo (id int PRIMARY KEY, title text)' && psql -q -U pggql -d unset -c 'CREATE TABLE todo (id int PRIMARY KEY, title text)'"],
                       check=True, stdout=subprocess.DEVNULL)
        bind("pggql", "127.0.0.1", database_port, "pggql", key)

        def write(name, text):
            path = directory / name
            path.write_text(text)
            return path

        base = dict(clean, PG_GQL_DB_PORT=database_port, PG_GQL_DB_PASSWORD=key, PG_GQL_ADMIN_SECRET=key,
                    PG_GQL_LISTEN_HOST="127.0.0.1")
        server = str(BIN / "pg-gql-server")
        catalog = directory / "catalog.json"
        subprocess.run([server], env=dict(base, PG_GQL_TRACKED_TABLES="todo", PG_GQL_EXPORT_SCHEMA_FILE=str(catalog)),
                       check=True, stderr=subprocess.DEVNULL, timeout=60)
        good = write("good.json", json.dumps(GOOD))

        public, management = free_port(), free_port()
        running = subprocess.Popen([server], env=dict(base, PG_GQL_METADATA_FILE=str(good), PG_GQL_LISTEN_PORT=public,
                                                      PG_GQL_MANAGEMENT_PORT=management),
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        scope.callback(running.wait, timeout=10)
        scope.callback(running.terminate)
        wait(lambda: running.poll() is None and http_ok("http://127.0.0.1:" + public + "/readyz"), "server")

        library = ctypes.CDLL(str(LIBRARY))
        library.pg_gql_connect.restype = ctypes.c_void_p
        library.pg_gql_connect.argtypes = [ctypes.c_char_p, ctypes.c_uint16] + [ctypes.c_char_p] * 3
        library.pg_gql_load_project.restype = ctypes.c_void_p
        library.pg_gql_load_project.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
        library.pg_gql_require_tenancy.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
        library.pg_gql_last_error.restype = ctypes.c_char_p
        library.pg_gql_free_schema.argtypes = [ctypes.c_void_p]
        library.pg_gql_close.argtypes = [ctypes.c_void_p]

        def connect(database):
            connection = library.pg_gql_connect(b"127.0.0.1", int(database_port), b"pggql", key.encode(), database)
            assert connection, library.pg_gql_last_error()
            scope.callback(library.pg_gql_close, connection)
            return connection

        embedded = connect(b"pggql")

        def refused_at_startup(environment, expected):
            done = subprocess.run([server], env=environment, capture_output=True, text=True, timeout=60)
            assert done.returncode != 0 and all(one in done.stderr for one in expected), (expected, done.returncode, done.stderr[-600:])

        def command(*args):
            done = subprocess.run([str(BIN / "pg-gql"), *map(str, args)], capture_output=True, text=True, timeout=60,
                                  env=dict(clean, PG_GQL_ADMIN_SECRET=key))
            return done.returncode, done.stdout

        url = "http://127.0.0.1:" + management
        for name, (declaration, *expected) in REFUSED.items():
            path = write("bad.json", declaration)
            code, out = command("bundle", path, catalog)
            assert code != 0 and json.loads(out) == dict(zip(("error", "message", "path"), expected)), ("CLI", name, out)
            refused_at_startup(dict(base, PG_GQL_METADATA_FILE=str(path), PG_GQL_LISTEN_PORT=free_port()), expected)
            assert not library.pg_gql_load_project(embedded, declaration.encode()), ("C", name)
            said = library.pg_gql_last_error().decode()
            assert all(one in said for one in expected), ("C", name, said)
            current = json.loads(command("status", url)[1])["revision"]
            # Sent as text: a duplicate key must reach the server as written.
            # There it is refused with the request, before the metadata is looked at.
            response = post_text(url + "/revision", '{"expected":"%s","metadata":%s}' % (current, declaration), key)
            answer = json.loads(response[1])
            assert response[0] != 200 and [answer[key] for key in ("error", "message", "path") if key in answer] == (expected[:1] if name == "duplicate key" else expected), ("activation", name, response)
            assert json.loads(command("status", url)[1])["revision"] == current, name

        # The same good declaration is accepted by each.
        assert command("bundle", good, catalog)[0] == 0
        schema = library.pg_gql_load_project(embedded, json.dumps(GOOD).encode())
        assert schema, library.pg_gql_last_error()
        scope.callback(library.pg_gql_free_schema, schema)

        # No library or setting gets round the project lock.
        assert not library.pg_gql_load_project(connect(b"unset"), json.dumps(GOOD).encode())
        assert b"ProjectNotSetUp" in library.pg_gql_last_error()
        served = dict(base, PG_GQL_METADATA_FILE=str(good), PG_GQL_LISTEN_PORT=free_port())
        refused_at_startup(dict(served, PG_GQL_DB_NAME="unset"), ["ProjectNotSetUp"])
        for name, value, expected in (
                ("PG_GQL_STATEMENT_TIMEOUT_MS", "0", "UnknownSetting"),
                ("PG_GQL_ALLOW_UNLOCKED", "true", "UnknownSetting"),
                ("PG_GQL_TRACKED_TABLES", "todo", "ConflictingTrackingConfiguration"),
                ("PG_GQL_DB_STATEMENT_TIMEOUT_MS", "0", "InvalidPositiveConfiguration"),
                ("PG_GQL_DEV_MODE", "true", "DevModeWithCredentials")):
            refused_at_startup(dict(served, **{name: value}), [expected])
        # A file that cannot be taken is named by its setting. One just within the limit is taken.
        limit = 16 * 1024 * 1024
        for path, expected in ((write("long.json", json.dumps(GOOD) + " " * limit), f"PG_GQL_METADATA_FILE names a file of over {limit} bytes"),
                               (directory / "missing.json", "PG_GQL_METADATA_FILE names a file that cannot be read")):
            refused_at_startup(dict(served, PG_GQL_METADATA_FILE=str(path)), [expected])
        assert command("bundle", write("long.json", json.dumps(GOOD) + " " * (limit - 4096)), catalog)[0] == 0
        # A declaration for a tenant-bound library host must fit the database.
        manifest = {"project": "fixture", "isolation": "database", "serves": "main",
                    "tenants": [{"id": "main", "target": "main", "epoch": 1}]}
        for changes, expected in (({"isolation": None}, "MissingIsolation"), ({"project": "other"}, "ProjectMismatch"),
                                  ({"compatibility": True}, "InvalidTenancyManifest")):
            changed = {k: v for k, v in dict(manifest, **changes).items() if v is not None}
            assert library.pg_gql_require_tenancy(schema, json.dumps(changed).encode()) == -1, changes
            assert expected.encode() in library.pg_gql_last_error(), (changes, library.pg_gql_last_error())
        assert library.pg_gql_require_tenancy(schema, json.dumps(manifest).encode()) == 0, library.pg_gql_last_error()
    print(f"standard e2e passed: {len(REFUSED)} declarations refused alike by CLI, startup, activation and C")


def post_text(url, text, key):
    from urllib.error import HTTPError
    from urllib.request import Request, urlopen
    request = Request(url, text.encode(), {"content-type": "application/json", "x-hasura-admin-secret": key})
    try:
        with urlopen(request, timeout=30) as response:
            return response.status, response.read().decode()
    except HTTPError as error:
        with error:
            return error.code, error.read().decode()


if __name__ == "__main__":
    main()
