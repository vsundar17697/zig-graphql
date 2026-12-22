"""Actions from an OpenAPI document (G5.01): what the command writes serves as it
stands, once a role is named, and calls the service as the document says.

    zig build && python3 test/cli/openapi_actions_e2e.py
"""
import contextlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import threading
from urllib.parse import parse_qsl, urlsplit

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test", "test/replay"):
    sys.path.insert(0, str(ROOT / directory))
from bind import bind  # noqa: E402
import replay  # noqa: E402

DOCUMENT = """openapi: 3.0.3
info: {title: pets, version: "1"}
paths:
  /pets/{pet-id}:
    parameters:
      - {name: pet-id, in: path, required: true, schema: {type: string}}
    get:
      operationId: getPet
      parameters:
        - {name: with.toys, in: query, schema: {type: boolean}}
        - {name: limit, in: query, schema: {type: integer}}
        - {name: X-Trace, in: header, required: true, schema: {type: string}}
      responses:
        "200":
          content:
            application/json:
              schema: {$ref: "#/components/schemas/Pet"}
  /pets:
    post:
      operationId: addPet
      requestBody:
        required: true
        content:
          application/json:
            schema: {$ref: "#/components/schemas/Pet"}
      responses:
        "201":
          content:
            application/json:
              schema: {type: array, items: {$ref: "#/components/schemas/Pet"}}
  /pets/{pet-id}/photo:
    put:
      operationId: setPhoto
      requestBody:
        required: true
        content:
          image/png: {}
      responses:
        "200":
          content:
            application/json:
              schema: {type: boolean}
components:
  schemas:
    Pet:
      type: object
      required: [name]
      properties:
        id: {type: integer, format: int64, readOnly: true}
        name: {type: string}
        kind: {type: string, enum: [cat, dog]}
        friend: {$ref: "#/components/schemas/Pet"}
        tags: {type: array, items: {type: string}}
"""
CALLS = []


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def take(self):
        body = self.rfile.read(int(self.headers.get("content-length") or 0)).decode()
        parts = urlsplit(self.path)
        CALLS.append({"method": self.command, "path": parts.path, "query": sorted(parse_qsl(parts.query)),
                      "body": json.loads(body) if body else None, "trace": self.headers.get("x-trace"),
                      "key": self.headers.get("x-key")})
        status, answer = 200, {"id": 9007199254740993, "name": "Rex", "kind": "dog", "friend": {"name": "Tom"}}
        if parts.path.endswith("/missing"):
            status, answer = 404, {"message": "no such pet"}
        elif parts.path.endswith("/broken"):
            answer = {"kind": "dog"}
        elif self.command == "POST":
            status, answer = 201, [answer]
        data = json.dumps(answer).encode()
        with contextlib.suppress(OSError):
            self.send_response(status)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    do_GET = do_POST = do_PUT = take


def generate(directory, base, *options):
    source, target = Path(directory) / "pets.yaml", Path(directory) / "actions.json"
    source.write_text(DOCUMENT)
    done = subprocess.run([ROOT / "zig-out/bin/pg-gql", "openapi-actions", source, base, target, *options],
                          capture_output=True, text=True, timeout=60)
    return done.returncode, json.loads(done.stdout), json.loads(target.read_text())


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_address[1]}/v1"
    password, key = secrets.token_hex(16), secrets.token_hex(32)
    with contextlib.ExitStack() as scope, tempfile.TemporaryDirectory() as directory:
        scope.callback(server.shutdown)

        code, report, made = generate(directory, base)
        assert code == 0 and report["actions"] == 2, (code, report)
        assert [s["operation"] for s in report["skipped"]] == ["setPhoto"], report
        assert generate(directory, base, "--operations", "getPet")[1]["actions"] == 1
        for named in ("setPhoto", "absent"):
            assert generate(directory, base, "--operations", named)[0] == 2, named

        # The two things the document cannot say: who may call, and a credential.
        for action in made["actions"]:
            action["roles"] = ["user"]
            action["headers"] = [{"name": "x-key", "value_from_env": "PETS_KEY"}]

        db = replay.docker("run", "-d", "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql",
                           "-e", "POSTGRES_PASSWORD=" + password, replay.POSTGRES)
        scope.callback(replay.docker, "rm", "-f", "-v", db)
        replay.wait(lambda: subprocess.run(["docker", "exec", db, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql"]
                                           ).returncode == 0, "database startup")
        replay.docker("exec", db, "psql", "-q", "-U", "pggql", "-d", "pggql", "-c", "CREATE DATABASE app")
        replay.docker("exec", db, "psql", "-q", "-U", "pggql", "-d", "app", "-c", "CREATE TABLE todo (id serial PRIMARY KEY)")
        db_port = replay.port(db, 5432)
        bind("app", "127.0.0.1", db_port, "pggql", password)

        file = Path(directory) / "metadata.json"
        file.write_text(json.dumps(dict(
            made, version=1, tables=["todo"],
            roles=[{"name": r, "select": [{"collection": "todo", "columns": ["id"], "predicate": {}}]} for r in ("user", "other")])))
        clean = {k: v for k, v in os.environ.items() if not k.startswith("PG")}
        chosen = replay.free_port()
        environment = dict(clean, PG_GQL_DB_PORT=db_port, PG_GQL_DB_PASSWORD=password, PG_GQL_DB_NAME="app",
                           PG_GQL_ADMIN_SECRET=key, PG_GQL_METADATA_FILE=str(file), PG_GQL_LISTEN_HOST="127.0.0.1",
                           PG_GQL_LISTEN_PORT=chosen, PETS_KEY="k1")
        log = open(Path(directory) / "server.log", "w+")
        scope.callback(log.close)
        process = subprocess.Popen([ROOT / "zig-out/bin/pg-gql-server"], stdout=subprocess.DEVNULL, stderr=log,
                                   env=environment)
        scope.callback(process.wait, timeout=30)
        scope.callback(process.kill)
        url = "http://127.0.0.1:" + chosen
        replay.wait(lambda: process.poll() is None and replay.http_ok(url + "/readyz"), "pg-gql startup")

        def ask(query, role="user"):
            headers = {"x-hasura-admin-secret": key, "x-hasura-role": role}
            start = len(CALLS)
            answer = replay.post(url + "/v1/graphql", {"query": query}, headers)["body"]
            return answer, CALLS[start:]

        answer, calls = ask('{ getPet(pet_id: "a/b?c", with_toys: true, X_Trace: "t1") { id name kind friend { name } tags } }')
        assert answer == {"data": {"getPet": {"id": 9007199254740993, "name": "Rex", "kind": "dog",
                                              "friend": {"name": "Tom"}, "tags": None}}}, (answer, log.seek(0), log.read()[-1500:])
        assert calls == [{"method": "GET", "path": "/v1/pets/a%2Fb%3Fc", "query": [("with.toys", "true")], "body": None,
                          "trace": "t1", "key": "k1"}], calls

        answer, calls = ask('mutation { addPet(body: {name: "Ada", kind: cat, friend: {name: "Bo"}}) { name } }')
        assert answer == {"data": {"addPet": [{"name": "Rex"}]}}, answer
        assert [(c["method"], c["path"], c["body"]) for c in calls] == [
            ("POST", "/v1/pets", {"name": "Ada", "kind": "cat", "friend": {"name": "Bo"}})], calls

        # The service's own refusal, an answer short of its schema, a value
        # outside an enum, a property only the service writes, and a role not named.
        answer, _ = ask('{ getPet(pet_id: "missing", X_Trace: "t") { name } }')
        assert answer["errors"][0]["message"] == "no such pet", answer
        answer, _ = ask('{ getPet(pet_id: "broken", X_Trace: "t") { kind } }')
        assert "errors" in answer and not answer.get("data"), answer
        for query, role in (('mutation { addPet(body: {name: "A", kind: cow}) { name } }', "user"),
                            ('mutation { addPet(body: {name: "A", id: 1}) { name } }', "user"),
                            ('{ getPet(pet_id: "1") { name } }', "user"),
                            ('{ getPet(pet_id: "1", X_Trace: "t") { name } }', "other")):
            answer, calls = ask(query, role)
            assert "errors" in answer and not calls, (query, role, answer)
    print("actions from OpenAPI passed: generated, served, and called as the document says")


if __name__ == "__main__":
    main()
