"""examples/photos in a browser, on Hasura v2 and on pg-gql, unchanged.

People sign in at authentik, read, write and follow each other's changes. The
same clicks must show the same words, log the same complaints and leave the same
rows. Then each tries what it may not, and both engines answer alike. Needs port
5174, where authentik lets this page sign in.

    zig build && (cd examples/photos/web && npm ci) && python3 test/app/photos_test.py [--shots prefix]
    python3 test/app/photos_test.py --write    # examples/photos/project, from hasura/metadata.json
"""
import argparse
import contextlib
import difflib
import functools
import http.server
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import zlib

ROOT = Path(__file__).resolve().parents[2]
for place in ("test", "test/replay"):
    sys.path.insert(0, str(ROOT / place))
from authentik import Authentik  # noqa: E402
import replay  # noqa: E402

PHOTOS = ROOT / "examples/photos"
CLAIMS = {"x-hasura-allowed-roles": {"path": "$.groups"}, "x-hasura-default-role": "user", "x-hasura-user-id": {"path": "$.sub"}}
# Every row, less the times, which are the clock's.
LEFT = """SELECT json_build_object(%s)"""
TABLES = ("person", "follow", "post", "photo", "post_tag", "reaction", "comment", "message", "notification")
DOCUMENTS = """import * as all from './src/operations.ts'; import { print } from 'graphql';
console.log(JSON.stringify(Object.fromEntries(Object.entries(all).map(([name, document]) => [name, print(document)]))))"""
SEEN = "{ post_by_pk(id: %d) { id } }"


def picture(path, turn):
    """A photograph's worth of detail, larger than the application keeps."""
    width, height = 900, 700
    rows = b"".join(b"\0" + bytes(value for x in range(width) for value in (
        (x * (3 + turn) ^ y * 5) & 255, (x + y * turn) & 255, (x * y >> 5) & 255)) for y in range(height))

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
                     + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def serve(scope, directory):
    """The built application, as any web server gives it."""
    class Quiet(http.server.SimpleHTTPRequestHandler):
        def log_message(self, *_):
            pass
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 5174), functools.partial(Quiet, directory=directory))
    scope.callback(server.server_close)
    scope.callback(server.shutdown)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return "http://localhost:5174"


def refusals(provider, urls):
    """What the screens never ask. Post 8 is nils's, who is private."""
    tokens = {name: provider.sign_in(name)["access_token"] for name in ("alice", "bob")}
    cases = {
        "a private post": ("alice", SEEN % 8, True),
        "its picture": ("alice", "{ photo(where: {post_id: {_eq: 8}}) { image } }", True),
        "its likes counted": ("alice", "{ reaction_aggregate(where: {post_id: {_eq: 8}}) { aggregate { count } } }", True),
        "a guess by filter": ("alice", '{ person(where: {posts: {caption: {_like: "Private%"}}}) { username } }', True),
        "a comment there": ("alice", 'mutation { insert_comment_one(object: {post_id: 8, body: "hello"}) { id } }', False),
        "a like there": ("alice", "mutation { insert_reaction_one(object: {post_id: 8}) { post_id } }", False),
        "a post as another": ("alice", 'mutation { insert_post_one(object: {author_id: "mira", caption: "x"}) { id } }', False),
        "a picture on another's post": ("alice", 'mutation { insert_photo_one(object: {post_id: 1, position: 5, image: "data:image/x"}) { post_id } }', False),
        "another's caption": ("alice", 'mutation { update_post(where: {id: {_eq: 1}}, _set: {caption: "x"}) { affected_rows } }', True),
        "another's post": ("bob", "mutation { delete_post_by_pk(id: 9) { id } }", True),
        "another's profile": ("bob", 'mutation { update_person(where: {}, _set: {bio: "x"}) { returning { id } } }', True),
        "another's comment": ("bob", "mutation { delete_comment(where: {}) { affected_rows } }", True),
        "another's messages": ("bob", '{ message(where: {sender_id: {_neq: "bob"}, recipient_id: {_neq: "bob"}}) { body } }', True),
        "another's notifications": ("bob", "{ notification(order_by: {id: asc}) { kind actor_id } }", True),
        "accepting himself": ("bob", 'mutation { insert_follow_one(object: {followee_id: "nils", accepted: true}) { accepted } }', False),
        "asking, then accepting himself": ("bob", """mutation { insert_follow_one(object: {followee_id: "nils"}) { accepted }
            update_follow(where: {followee_id: {_eq: "nils"}}, _set: {accepted: true}) { affected_rows } }""", True),
        "following himself": ("bob", 'mutation { insert_follow_one(object: {followee_id: "bob"}) { accepted } }', False),
        "writing a notification": ("bob", 'mutation { insert_notification_one(object: {person_id: "alice", kind: like}) { id } }', False),
        "a name that is taken": ("bob", 'mutation { insert_person_one(object: {username: "mira", name: "x"}) { id } }', False),
        "a post with one bad picture": ("bob", """mutation { insert_post_one(object: {caption: "half", photos: {data: [
            {position: 0, image: "data:image/x"}, {position: 0, image: "data:image/x"}]}}) { id } }""", False),
    }
    for what, (name, query, answered) in cases.items():
        found = {engine: replay.post(url + "/v1/graphql", {"query": query}, {"authorization": "Bearer " + tokens[name]})["body"].get("data", "refused")
                 for engine, url in urls.items()}
        assert found["hge"] == found["zig"] and (found["zig"] != "refused") == answered, (what, found)
    print(f"permissions: {len(cases)} cases the same on both")


def main():
    arguments = argparse.ArgumentParser()
    arguments.add_argument("--shots", help="where to put pictures, as a prefix")
    arguments.add_argument("--write", action="store_true", help="write the converted project and stop")
    given = arguments.parse_args()
    clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
    source = json.loads((PHOTOS / "hasura/metadata.json").read_text())
    seed = "".join(p.read_text() for p in sorted((PHOTOS / "migrations").glob("*.sql"))) + (PHOTOS / "dev/seeds/0001_people.sql").read_text()
    web = PHOTOS / "web"

    def run(*command, **options):
        done = subprocess.run(command, capture_output=True, text=True, **{"timeout": 120, "env": clean, **options})
        assert done.returncode == 0, done.stdout[-3000:] + done.stderr[-3000:]
        return done.stdout

    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        for turn, name in enumerate(("one", "two")):
            picture(directory / f"{name}.png", turn)
        documents = json.loads(run("node", "--experimental-strip-types", "--input-type=module", "-e", DOCUMENTS, cwd=web))
        site = directory / "site"
        run("npm", "run", "build", "--", "--outDir", site, cwd=web)
        app = serve(scope, site)
        provider = None if given.write else Authentik(scope)

        def configure(metadata, admin):
            admin({"type": "replace_metadata", "version": 2, "args": {"allow_inconsistent_metadata": False, "metadata": metadata}})

        def prepare(_, environment):
            catalog, clients, out = directory / "catalog.json", directory / "clients", directory / "converted"
            run(ROOT / "zig-out/bin/pg-gql-server", env=dict(
                environment, PG_GQL_TRACKED_TABLES=",".join("public." + table for table in TABLES),
                PG_GQL_EXPORT_FUNCTIONS="search_people,post_headline", PG_GQL_EXPORT_SCHEMA_FILE=str(catalog)))
            clients.mkdir()
            for name, text in documents.items():
                (clients / f"{name}.graphql").write_text(text)
            run(ROOT / "zig-out/bin/pg-gql", "convert", PHOTOS / "hasura/metadata.json", catalog, out,
                "--project", "photos", "--isolation", "database", "--clients", clients)
            if given.write:
                for made in (out / "project").iterdir():
                    shutil.copy(made, PHOTOS / "project" / made.name)
            for made in (out / "project").iterdir():
                assert made.read_text() == (PHOTOS / "project" / made.name).read_text(), f"{made.name}: run with --write"
            for name, text in documents.items():
                assert "".join((out / f"clients/{name}.graphql").read_text().split()) == "".join(text.split()), name
            return json.loads((PHOTOS / "project/metadata.json").read_text())

        if given.write:
            replay.run_engines([], source, seed, configure, prepare)
            return
        provider.ready()

        def observe(urls, _, psql):
            found = {}
            for engine, url in urls.items():
                (site / "config.json").write_text(json.dumps({"graphql": url + "/v1/graphql", "issuer": provider.issuer(), "client": "app"}))
                found[engine] = json.loads(run("node", ROOT / "test/app/photos.mjs", timeout=400, env=dict(
                    clean, APP=app, PICTURES=str(directory), SHOTS=f"{Path(given.shots).resolve()}-{engine}" if given.shots else "")))
                stopped = [problem for problem in found[engine]["problems"] if problem.startswith("stopped")]
                assert not stopped, (engine, found[engine]["problems"], found[engine]["seen"][-1:])
            refusals(provider, urls)
            rows = ", ".join(f"'{table}', (SELECT json_agg(r ORDER BY r::text) FROM (SELECT to_jsonb(t) - 'created_at' r FROM {table} t) x)" for table in TABLES)
            for engine in urls:
                found[engine]["left"] = json.loads(psql(engine, LEFT % rows, "-tA"))
            before, after = (json.dumps(found[engine], indent=1).splitlines() for engine in ("hge", "zig"))
            assert before == after, "\n".join(difflib.unified_diff(before, after, "v2", "pg-gql", lineterm="", n=12))[:6000]
            assert not found["zig"]["problems"], found["zig"]["problems"]
            print(f"the application: {len(found['zig']['seen'])} steps the same on both")

        audience = {"audience": "app", "issuer": provider.issuer()}
        replay.run_engines(
            [], source, seed, configure, prepare, observe=observe, network=provider.network,
            hasura={"HASURA_GRAPHQL_JWT_SECRET": json.dumps({
                **audience, "claims_map": CLAIMS, "jwk_url": "http://authentik:9000/application/o/app/jwks/"})},
            server=dict(PG_GQL_JWT_ISSUER=audience["issuer"], PG_GQL_JWT_AUDIENCE="app", PG_GQL_JWT_CLAIMS=json.dumps({"map": CLAIMS}),
                        PG_GQL_CORS_ORIGINS=app))
    print("photos application passed")


if __name__ == "__main__":
    main()
