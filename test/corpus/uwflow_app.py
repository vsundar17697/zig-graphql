"""UW Flow itself, in a browser, on Hasura v2 and on pg-gql (G4.06): its own
client and its own Go service, which signs people in and serves the search data.

Each engine gets a database, a service and a client of its own, behind one
address as its proxy has it. Against v2 the application is unchanged. Against
pg-gql it has the two changes the import asks for: the ratings its client sorts
are strings there, and its tokens name an issuer, an audience and a subject. The
same clicks on every screen must show the same text and leave the same rows.

    zig build && python3 test/corpus/uwflow_app.py --sources zig-out/pilots

Needs Bun, Go and Poppler's C++ headers (libpoppler-cpp-dev), as the application
does.
"""
import argparse
import contextlib
import datetime
import difflib
import http.client
import http.server
import json
import mimetypes
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
import tempfile
import threading
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
for place in ("test", "test/replay"):
    sys.path.insert(0, str(ROOT / place))
import pilots  # noqa: E402
import replay  # noqa: E402

CASE, CLIENT = pilots.HERE / "pilots/uwflow", pilots.HERE / "pilots/uwflow-client"
ISSUER = "uwflow"
# Passwords the service can check, and enough courses, reviews and sections for every screen to have something on it.
MORE = """CREATE EXTENSION IF NOT EXISTS pgcrypto;
UPDATE secret.user_email SET password_hash = crypt('correct horse', gen_salt('bf', 4));
INSERT INTO course (id, code, name, description, authoritative) VALUES
  (4, 'cs145', 'Designing Functional Programs (Advanced Level)', 'The same, further.', true), (5, 'math147', 'Calculus 1 (Advanced Level)', 'Limits.', true);
SELECT setval('course_id_seq', 5);
INSERT INTO course_section (id, class_number, course_id, term_id, section_name, enrollment_capacity, enrollment_total, updated_at, is_online) VALUES
  (5, 1005, 1, 1261, 'LEC 002', 60, 20, '2026-01-02T00:00:00Z', false), (6, 1006, 1, 1261, 'LEC 003', 60, 60, '2026-01-02T00:00:00Z', false);
SELECT setval('course_section_id_seq', 6);
INSERT INTO section_meeting (section_id, prof_id, location, start_seconds, end_seconds, start_date, end_date, days, is_cancelled, is_closed, is_tba) VALUES
  (5, 2, 'EXAMPLE 301', 54000, 57000, '2026-01-05', '2026-04-10', ARRAY['M', 'W', 'F'], false, false, false),
  (6, 1, 'EXAMPLE 302', 50400, 53400, '2026-01-05', '2026-04-10', ARRAY['T', 'Th'], false, false, false);
INSERT INTO shared_group (id, name, created_by) VALUES (2, 'Seeded chess club', 1);
SELECT setval('shared_group_id_seq', 2);
INSERT INTO shared_group_member (group_id, user_id, status) VALUES (2, 1, 'member');
-- What the invitation it mails says.
INSERT INTO shared_group_invite (group_id, invited_email, invited_by, secret_key) VALUES (1, 'ben@example.test', 1, repeat('0123abcd', 4));
"""
# The service refuses a schedule whose term is over, by today's date: a term that never is.
AHEAD = """INSERT INTO term (id, start_date, end_date) VALUES ({id}, '{year}-{month:02}-05', '{year}-{month:02}-28');
INSERT INTO course_section (id, class_number, course_id, term_id, section_name, enrollment_capacity, enrollment_total, updated_at, is_online) VALUES
  (7, 3001, 1, {id}, 'LEC 001', 60, 20, '2026-01-02T00:00:00Z', false), (8, 3002, 2, {id}, 'LEC 001', 60, 60, '2026-01-02T00:00:00Z', false);
SELECT setval('course_section_id_seq', 8);
INSERT INTO section_meeting (section_id, prof_id, location, start_seconds, end_seconds, start_date, end_date, days, is_cancelled, is_closed, is_tba) VALUES
  (7, 1, 'EXAMPLE 401', 36000, 39000, '{year}-{month:02}-05', '{year}-{month:02}-28', ARRAY['M', 'W'], false, false, false),
  (8, 2, 'EXAMPLE 402', 50400, 53400, '{year}-{month:02}-05', '{year}-{month:02}-28', ARRAY['T', 'Th'], false, false, false);
INSERT INTO user_schedule (user_id, section_id, location) VALUES (1, 7, 'EXAMPLE 401');
"""
SIGNED = """		RegisteredClaims: jwt.RegisteredClaims{
			Issuer:    "uwflow",
			Audience:  jwt.ClaimStrings{"uwflow"},
			Subject:   strconv.Itoa(userId),
"""


def run(*command, **options):
    done = subprocess.run([str(part) for part in command], capture_output=True, text=True, **options)
    assert done.returncode == 0, (command, done.stdout[-3000:] + done.stderr[-3000:])
    return done.stdout


def build(repository, directory, clean):
    """The client twice and the service twice: as they are, and as they are after the import."""
    for engine in ("hge", "zig"):
        home = directory / engine
        if (home / "service").exists():
            continue
        shutil.copytree(repository / "frontend", home / "frontend", ignore=shutil.ignore_patterns("node_modules", "build"))
        shutil.copytree(repository / "flow", home / "flow")
        if engine == "zig":
            run("git", "apply", "--unsafe-paths", "--directory", home, CLIENT / "numeric-ratings.patch", cwd="/")
            signer = home / "flow/api/serde/jwt.go"
            text = signer.read_text()
            opening = SIGNED.splitlines(True)[0]
            assert text.count(opening) == 1
            signer.write_text(text.replace(opening, SIGNED))
        run("bun", "install", "--frozen-lockfile", "--ignore-scripts", cwd=home / "frontend", env=clean, timeout=600)
        run("bun", "scripts/build.js", cwd=home / "frontend", env=dict(clean, NODE_OPTIONS="--openssl-legacy-provider"), timeout=600)
        run("go", "build", "-o", home / "service", "./api", cwd=home / "flow", env=clean, timeout=900)


def front(home, engine_url, service_port):
    """What the application's own proxy does: its files, `/graphql` and `/api`. Keeps the questions an engine refused."""
    files, refused = home / "frontend/build", []

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *arguments):
            pass

        def answer(self, status, kind, body):
            self.send_response(status)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            with contextlib.suppress(BrokenPipeError):  # the page it was for is gone
                self.wfile.write(body)

        def passed(self):
            body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
            if self.path.startswith("/graphql"):
                host, path = engine_url.removeprefix("http://"), "/v1/graphql"
            elif self.path.startswith("/api/"):
                host, path = f"127.0.0.1:{service_port}", self.path.removeprefix("/api")
            else:
                found = files / self.path.split("?")[0].lstrip("/")
                found = found if found.is_file() else files / "index.html"
                return self.answer(200, mimetypes.guess_type(found.name)[0] or "application/octet-stream", found.read_bytes())
            upstream = http.client.HTTPConnection(host, timeout=60)
            upstream.request(self.command, path, body, {name: self.headers[name] for name in ("Authorization", "Content-Type") if self.headers[name]})
            response = upstream.getresponse()
            answer = response.read()
            if path == "/v1/graphql" and "errors" in json.loads(answer):
                refused.append((json.loads(body), {name: self.headers[name] for name in ("Authorization",) if self.headers[name]}, json.loads(answer)))
            self.answer(response.status, response.headers.get("Content-Type", "text/plain"), answer)
            upstream.close()
        do_GET = do_POST = do_DELETE = passed

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server, refused


def main():
    arguments = argparse.ArgumentParser()
    arguments.add_argument("--sources", required=True)
    arguments.add_argument("--built", help="a directory that keeps what is built")
    arguments.add_argument("--shots", help="a directory for pictures")
    given = arguments.parse_args()
    pin = pilots.PINS["uwflow"]
    repository = Path(given.sources).resolve() / pin["repo"]
    head = run("git", "-C", repository, "rev-parse", "HEAD").strip()
    assert head == pin["commit"], f"{repository} is at {head}, not {pin['commit']}"
    project = repository / pin["project"] / pin["hasura"]
    documents = pilots.read_documents("uwflow", repository)
    source = pilots.metadata_from_directory(project / "metadata")
    seed = ";\n".join((path / "up.sql").read_text() for _, path in sorted((int(p.name.split("_")[0]), p) for p in (project / "migrations/default").iterdir()))
    today = datetime.date.today()
    year, month = (today.year + 1, 1) if today.month > 8 else (today.year, 9 if today.month > 4 else 5)
    term = {1: "Winter", 5: "Spring", 9: "Fall"}[month] + f" {year}"
    seed += ";\n" + (CASE / "seed.sql").read_text() + MORE + AHEAD.format(id=(year - 1900) * 10 + month, year=year, month=month)
    tables = json.loads((CASE / "scenario.json").read_text())["tables"]
    clean = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
    key, where = secrets.token_hex(32), {}

    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        built = Path(given.built).resolve() if given.built else directory / "built"
        build(repository, built, clean)

        def configure(metadata, admin):
            admin({"type": "replace_metadata", "version": 2, "args": {"allow_inconsistent_metadata": False, "metadata": metadata}})

        def prepare(_, environment):
            where["port"] = environment["PG_GQL_DB_PORT"]
            catalog, clients = directory / "catalog.json", directory / "clients"
            held = source["sources"][0]
            run(ROOT / "zig-out/bin/pg-gql-server", timeout=120, env=dict(
                environment, PG_GQL_TRACKED_TABLES=",".join(f"{t['table']['schema']}.{t['table']['name']}" for t in held["tables"]),
                PG_GQL_EXPORT_FUNCTIONS=",".join(f["function"]["name"] for f in held["functions"]), PG_GQL_EXPORT_SCHEMA_FILE=str(catalog)))
            clients.mkdir()
            for name, document in documents.items():
                (clients / f"{name}.graphql").write_text(document["text"])
            (directory / "v2.json").write_text(json.dumps(source))
            run(ROOT / "zig-out/bin/pg-gql", "convert", directory / "v2.json", catalog, directory / "converted", "--project", "uwflow",
                "--isolation", "database", "--clients", clients, timeout=120, env=environment)
            # Nothing in its documents changes, so the client's own are what runs.
            for name, document in documents.items():
                assert "".join((directory / f"converted/clients/{name}.graphql").read_text().split()) == "".join(document["text"].split()), name
            return json.loads((directory / "converted/project/metadata.json").read_text())

        def observe(urls, password, psql):
            screens, failed = {}, {}
            for engine, url in urls.items():
                service_port = replay.free_port()
                log = directory / f"{engine}.log"
                with log.open("w") as sink:
                    service = subprocess.Popen([built / engine / "service"], stdout=sink, stderr=sink, env=dict(
                        clean, API_PORT=service_port, HASURA_GRAPHQL_JWT_KEY=key, POSTGRES_DB=engine, POSTGRES_HOST="127.0.0.1", POSTGRES_PASSWORD=password,
                        POSTGRES_PORT=where["port"], POSTGRES_USER="pggql", RUN_MODE="prod", UW_API_KEY_V3="none"))
                scope.callback(service.wait, timeout=20)
                scope.callback(service.terminate)
                replay.wait(lambda: replay.http_ok(f"http://127.0.0.1:{service_port}/data/search"), "the application's service")
                server, refused = front(built / engine, url, service_port)
                scope.callback(server.shutdown)
                shots = given.shots and Path(given.shots).resolve() / engine
                done = subprocess.run(["node", CLIENT / "drive.mjs"], capture_output=True, text=True, timeout=600,
                                      env=dict(clean, APP=f"http://127.0.0.1:{server.server_port}", SHOTS=str(shots or ""), AHEAD=term,
                                               TRANSCRIPT=str(repository / "flow/api/parse/transcript/testdata/transcript-simple.pdf")))
                assert done.returncode == 0, done.stderr[-3000:]
                screens[engine] = json.loads(done.stdout)
                failed[engine] = screens[engine].pop("failed")
                assert not screens[engine]["stopped"], (engine, screens[engine]["stopped"], [(asked["operationName"], asked["variables"], said) for asked, _, said in refused], log.read_text()[-1500:])
                # Some are asked by a page about to be left, so how many come varies. The other must refuse the same.
                for asked, headers, said in refused:
                    for other in urls.values():
                        with urllib.request.urlopen(urllib.request.Request(f"{other}/v1/graphql", json.dumps(asked).encode(), {"Content-Type": "application/json", **headers}), timeout=60) as reply:
                            assert "errors" in json.load(reply), (engine, asked["operationName"], asked["variables"], said, other)
                # Nor is it certain that a page about to be left lives to log its refusal.
                logged = [f"[GQL Error]: Message: {error['message']}," for _, _, said in refused for error in said["errors"]]
                screens[engine]["problems"] = [problem for problem in screens[engine]["problems"] if not any(one in problem for one in logged)]
                screens[engine]["left"] = {table["name"]: pilots.normalize(json.loads(psql(engine,
                    f"SELECT coalesce(jsonb_agg(to_jsonb(t) ORDER BY {table['order']}), '[]') FROM {table['name']} t", "-tA"))) for table in tables}
                for one in screens[engine]["left"]["public.user"]:  # made up for whoever signs up
                    one["secret_id"] = one["secret_id"] if one["secret_id"].startswith("synthetic") else "<secret>"
            if given.shots:
                (Path(given.shots) / "seen.json").write_text(json.dumps(screens, indent=1))
            before, after = (json.dumps(screens[engine], indent=1).splitlines() for engine in ("hge", "zig"))
            assert before == after, "\n".join([*difflib.unified_diff(before, after, "v2", "pg-gql", lineterm=""), "requests that failed:", json.dumps(failed, indent=1)])
            print(f"the application: {len(screens['zig']['seen'])} screens and steps the same on both")

        replay.run_engines(
            [], source, seed, configure, prepare, observe=observe,
            hasura={"HASURA_GRAPHQL_JWT_SECRET": json.dumps({"type": "HS256", "key": key}), "HASURA_GRAPHQL_UNAUTHORIZED_ROLE": "anonymous"},
            server={"PG_GQL_JWT_HS256_KEY": key, "PG_GQL_JWT_ISSUER": ISSUER, "PG_GQL_JWT_AUDIENCE": ISSUER, "PG_GQL_UNAUTHORIZED_ROLE": "anonymous"})
    print("uwflow application passed")


if __name__ == "__main__":
    main()
