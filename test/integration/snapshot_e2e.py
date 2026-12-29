"""Verify the migration, catalog export, and serving workflow over HTTP."""

import base64
import ctypes
import sys
import hmac
from http.client import HTTPConnection, HTTPResponse, IncompleteRead
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time
from contextlib import contextmanager
from decimal import Decimal
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import Request, urlopen
from uuid import uuid4

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from bind import bind  # noqa: E402


JWT_KEY = "snapshot-e2e-local-signing-key-only"
ADMIN_HEADERS = {"x-hasura-admin-secret": "snapshot-e2e-admin"}
# Loopback management listener of each running server, keyed by its public port.
MANAGEMENT = {}

SERVER = Path(__file__).resolve().parents[2] / "zig-out/bin/pg-gql-server"


def connection_settings():
    defaults = {
        "HOST": "127.0.0.1", "PORT": "15432", "USER": "pggql",
        "PASSWORD": "", "DATABASE": "pggql",
    }
    return {key: os.getenv(f"PGGQL_TEST_{key}", value) for key, value in defaults.items()}


def sql(db, statement):
    return subprocess.run(
        ["psql", "-XAt", "-v", "ON_ERROR_STOP=1", "-h", db["HOST"],
         "-p", db["PORT"], "-U", db["USER"], "-d", db["DATABASE"]],
        input=statement, text=True, stdout=subprocess.PIPE, check=True, timeout=15,
        env={**os.environ, "PGPASSWORD": db["PASSWORD"], **{
            f"PG{key}": os.environ[f"PGGQL_TEST_{key}"]
            for key in ("SSLMODE", "SSLROOTCERT") if f"PGGQL_TEST_{key}" in os.environ
        }},
    ).stdout.strip()


@contextmanager
def temporary_database():
    db = connection_settings()
    name = f"snapshot_e2e_{uuid4().hex}"
    sql(db, f'CREATE DATABASE "{name}"')
    try:
        bind(name)
        yield dict(db, DATABASE=name)
    finally:
        sql(db, f'DROP DATABASE "{name}"')


def server_env(db):
    env = {key: value for key, value in os.environ.items() if not key.startswith("PG_GQL_")}
    env.update({f"PG_GQL_DB_{key}": value for key, value in db.items() if key != "DATABASE"})
    for key in ("SSLMODE", "SSLROOTCERT"):
        if f"PGGQL_TEST_{key}" in os.environ:
            env[f"PG_GQL_DB_{key}"] = os.environ[f"PGGQL_TEST_{key}"]
    return dict(env, PG_GQL_DB_NAME=db["DATABASE"], PG_GQL_LISTEN_HOST="127.0.0.1")


def export(env, path):
    subprocess.run(
        [SERVER], env=dict(env, PG_GQL_EXPORT_SCHEMA_FILE=str(path)),
        check=True, timeout=15,
    )


def request(port, path, payload=None, headers=None, method=None, expect_media=None):
    body = None if payload is None else json.dumps(payload).encode()
    request_headers = {"Content-Type": "application/json", **(headers or {})}
    req = Request(f"http://127.0.0.1:{port}{path}", body, request_headers, method=method)
    with urlopen(req, timeout=6) as response:
        if expect_media is not None:
            assert response.headers.get_content_type() == expect_media, response.headers
            assert response.headers["Vary"] == "Accept, Accept-Encoding", response.headers
        return json.load(response)


@contextmanager
def serve(env, snapshot, verify_http=False, verify_workers=False, database_ready=True):
    with socket.socket() as listener, socket.socket() as second:
        listener.bind(("127.0.0.1", 0))
        second.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
        management = MANAGEMENT[port] = second.getsockname()[1]
    process = subprocess.Popen([SERVER], env=dict(
        env, PG_GQL_SCHEMA_FILE=str(snapshot), PG_GQL_LISTEN_PORT=str(port),
        PG_GQL_MANAGEMENT_PORT=str(management),
        # Room for an answer that no socket buffers whole.
        **({"PG_GQL_MAX_RESULT_BYTES": "16777216"} if verify_workers else {}),
    ))
    try:
        deadline = time.monotonic() + 10
        while True:
            if process.poll() is not None:
                raise RuntimeError(f"Server exited with code {process.returncode}")
            try:
                request(port, "/healthz")
                break
            except URLError as error:
                if time.monotonic() >= deadline:
                    raise RuntimeError("Server did not become ready") from error
                time.sleep(0.05)
        schema = request(port, "/v1/graphql", {"query": "{ __schema { queryType { fields { name } } } }"}, ADMIN_HEADERS)
        assert {"project", "task", "archive_task", "archived_tasks"} <= {
            field["name"] for field in schema["data"]["__schema"]["queryType"]["fields"]}, schema
        assert request(port, "/healthz") == {"status": "ok"}
        if database_ready:
            assert request(port, "/readyz") == {"status": "ok"}
        else:
            try:
                request(port, "/readyz")
            except HTTPError as error:
                with error:
                    assert error.code == 503 and json.load(error) == {"status": "unavailable"}
            else:
                raise AssertionError("Server reported ready with an unavailable database")
        if verify_http:
            verify_isolation(port, management)
            verify_origins(port)
            verify_limits(port)
            verify_get(port)
            verify_post_transport(port)
            verify_anonymous(port)
            verify_response_media(port)
            audit_modules = os.getenv("PGGQL_TEST_HTTP_AUDIT_PREFIX")
            if audit_modules:
                subprocess.run(
                    ["node", Path(__file__).with_name("graphql_http_audit.cjs"),
                     audit_modules, f"http://127.0.0.1:{port}/v1/graphql"],
                    env=dict(os.environ, PGGQL_TEST_HTTP_AUDIT_SECRET=ADMIN_HEADERS["x-hasura-admin-secret"]),
                    check=True, timeout=60,
                )
        if verify_workers:
            verify_worker_limit(port)
            verify_read_deadline(port)
            verify_keep_alive(port)
            verify_write_deadline(port)
            verify_metrics(port)
        yield lambda query, headers=ADMIN_HEADERS: request(
            port, "/v1/graphql", {"query": query}, headers
        )
    finally:
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


def expect(graphql, query, data):
    result = graphql(query)
    assert result == {"data": data}, result


def settle(port, others=0):
    """An answered client may be here before the server has closed its
    connection, which still counts. Waits until only this request's is left,
    and at most so many `others` that are held open."""
    deadline = time.monotonic() + 5
    while True:
        with urlopen(f"http://127.0.0.1:{MANAGEMENT[port]}/metrics", timeout=4) as response:
            active = response.read().partition(b"\npg_gql_http_connections_active ")[2]
        if int(active.split()[0]) <= 1 + others:
            return
        assert time.monotonic() < deadline, "Earlier connections stayed open"
        time.sleep(0.01)


def verify_worker_limit(port):
    address = ("127.0.0.1", port)
    settle(port)
    # An operator's connection takes no client's place.
    with socket.create_connection(("127.0.0.1", MANAGEMENT[port]), timeout=5):
        time.sleep(0.1)
        hold_worker_limit(address)


def closed(connection):
    try:
        return connection.recv(1) == b""
    except ConnectionResetError:
        return True


def hold_worker_limit(address):
    # Requests that are still arriving make no room, and past the margin of 32
    # the next one is refused.
    crowd = [socket.create_connection(address, timeout=5) for _ in range(2 + 32)]
    try:
        for connection in crowd:
            connection.sendall(b"GET /healthz HTTP/1.1\r\n")
        with socket.create_connection(address, timeout=5) as excess:
            assert closed(excess), "Overflow connection stayed open"
    finally:
        for connection in crowd:
            connection.close()
    settle(address[1], others=1)
    with socket.create_connection(address, timeout=5) as idle, \
            socket.create_connection(address, timeout=5) as second, \
            socket.create_connection(address, timeout=5) as newest:
        assert closed(idle), "The one that was idle longest stayed open"
        newest.sendall((
            "GET /healthz HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n"
            f"x-hasura-admin-secret: {ADMIN_HEADERS['x-hasura-admin-secret']}\r\n\r\n"
        ).encode())
        assert closed(second), "Idle connection stayed open"
        with HTTPResponse(newest) as response:
            response.begin()
            assert response.status == 200, response.status
            assert response.getheader("Connection") == "close"
            assert json.load(response) == {"status": "ok"}


def verify_read_deadline(port):
    address = ("127.0.0.1", port)
    with socket.create_connection(address, timeout=4) as stalled:
        stalled.sendall(b"GET /healthz HTTP/1.1\r\nHost:")
        assert stalled.recv(1) == b"", "Incomplete request header stayed open"
    with socket.create_connection(address, timeout=4) as stalled:
        stalled.sendall((
            "POST /v1/graphql HTTP/1.1\r\nHost: localhost\r\n"
            "Content-Type: application/json\r\nContent-Length: 10\r\n"
            f"x-hasura-admin-secret: {ADMIN_HEADERS['x-hasura-admin-secret']}\r\n\r\n"
            "{"
        ).encode())
        with HTTPResponse(stalled) as response:
            response.begin()
            assert response.status == 408, response.status
            assert json.load(response)["errors"][0]["message"] == "request body read deadline exceeded"


def verify_keep_alive(port):
    connection = HTTPConnection("127.0.0.1", port, timeout=4)
    try:
        connection.request("GET", "/healthz")
        with connection.getresponse() as response:
            assert response.status == 200 and json.load(response)["status"] == "ok"
        original = connection.sock
        assert original is not None

        body = json.dumps({"query": "{ task { title } }"})
        headers = {**ADMIN_HEADERS, "Content-Type": "application/json"}
        connection.request("POST", "/v1/graphql", body, headers=headers)
        with connection.getresponse() as response:
            assert response.status == 200
            assert json.load(response) == {"data": {"task": [{"title": "Plan"}]}}
        assert connection.sock is original, "POST changed the socket"

        connection.request("GET", "/healthz")
        with connection.getresponse() as response:
            assert response.status == 200 and response.getheader("Connection") == "close"
            assert json.load(response)["status"] == "ok"
        assert connection.sock is None, "Connection survived its request limit"

        connection.request("POST", "/v1/graphql", body, headers={
            **ADMIN_HEADERS, "Content-Type": "text/plain",
        })
        with connection.getresponse() as response:
            assert response.status == 415 and response.getheader("Connection") == "close"
            assert json.load(response)["errors"]
    finally:
        connection.close()


def verify_write_deadline(port):
    query = urlencode({"query": "{ archived_tasks { label } }"})
    with socket.socket() as stalled:
        stalled.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
        stalled.settimeout(5)
        stalled.connect(("127.0.0.1", port))
        stalled.sendall((
            f"GET /v1/graphql?{query} HTTP/1.1\r\nHost: localhost\r\n"
            f"x-hasura-admin-secret: {ADMIN_HEADERS['x-hasura-admin-secret']}\r\n\r\n"
        ).encode())
        with HTTPResponse(stalled) as response:
            response.begin()
            assert response.status == 200 and response.length > 8388608
            # The only worker answers others while this client leaves the rest
            # of the large response unread, until it has done so for too long.
            began = time.monotonic()
            assert request(port, "/v1/graphql", {"query": "{ task { title } }"}, ADMIN_HEADERS) == {"data": {"task": [{"title": "Plan"}]}}
            assert time.monotonic() - began < 0.9, "The stalled client held up another"
            time.sleep(2)
            try:
                response.read()
            except (IncompleteRead, ConnectionResetError):
                pass
            else:
                raise AssertionError("The stalled response was delivered in full")


def verify_metrics(port):
    settle(port)
    connection = HTTPConnection("127.0.0.1", MANAGEMENT[port], timeout=4)
    try:
        connection.request("GET", "/metrics")
        with connection.getresponse() as response:
            assert response.status == 200
            assert response.getheader("Content-Type").startswith("text/plain; version=0.0.4")
            lines = response.read().decode().splitlines()
        samples = dict(line.split() for line in lines if line and not line.startswith("#"))
        assert int(samples["pg_gql_http_connections_rejected_total"]) >= 1, samples
        assert int(samples["pg_gql_http_read_timeouts_total"]) >= 2, samples
        assert int(samples["pg_gql_http_write_timeouts_total"]) >= 1, samples
        assert samples["pg_gql_http_connections_active"] == "1", samples
        assert samples["pg_gql_db_pool_capacity"] == "5", samples
        assert int(samples["pg_gql_db_pool_idle"]) >= 1, samples
        assert samples["pg_gql_db_pool_reserved"] == "0", samples
        assert samples["pg_gql_db_pool_waiting"] == "0", samples
    finally:
        connection.close()


def verify_directives(graphql):
    expect(graphql, """
        query Probe($show: Boolean! = true) {
            task {
                ...TaskDetails @include(if: $show)
                id @skip(if: true)
            }
        }
        fragment TaskDetails on task { title }
    """, {"task": [{"title": "Plan"}]})
    for query, words in (
        ("{ task { title @unknown } }", "directive 'unknown' is not defined"),
        ("{ task { title @include(if: true) @include(if: false) } }", "directives are used more than once: ['include']"),
        ("query Probe @skip(if: true) { task { title } }", "directive 'skip' is not allowed on a query"),
        ("{ task { ...Details } } fragment Details on task @include(if: true) { title }", "unexpected '@' at line 1"),
    ):
        response = graphql(query)
        assert words in response["errors"][0]["message"], response
        assert response.get("data") is None, response

    response = graphql("""
        { __schema { directives { name locations args { name type { kind ofType { name } } } } } }
    """)
    directives = {item["name"]: item for item in response["data"]["__schema"]["directives"]}
    for name in ("skip", "include"):
        assert directives[name] == {
            "name": name,
            "locations": ["FIELD", "FRAGMENT_SPREAD", "INLINE_FRAGMENT"],
            "args": [{"name": "if", "type": {
                "kind": "NON_NULL", "ofType": {"name": "Boolean"},
            }}],
        }, directives[name]


def task_fields(graphql):
    result = graphql('{ __type(name: "task") { fields { name } } }')
    return {field["name"] for field in result["data"]["__type"]["fields"]}


def member_headers(project_id, role="member", actor="9223372036854775807", projects=None):
    def segment(value):
        return base64.urlsafe_b64encode(value).rstrip(b"=")

    header = segment(b'{"alg":"HS256","typ":"JWT"}')
    payload = segment(json.dumps({
        "iss": "snapshot-e2e", "aud": "snapshot-e2e",
        "exp": int(time.time()) + 300,
        "https://hasura.io/jwt/claims": {
            "x-hasura-default-role": role,
            "x-hasura-allowed-roles": [role],
            "x-hasura-project-id": str(project_id),
            **({"x-hasura-actor-id": actor} if actor is not None else {}),
            **({"x-hasura-project-ids": projects} if projects is not None else {}),
        },
    }).encode())
    message = header + b"." + payload
    signature = segment(hmac.digest(JWT_KEY.encode(), message, "sha256"))
    return {"Authorization": "Bearer " + (message + b"." + signature).decode()}


def verify_get(port):
    document = """
        mutation Write { delete_task_by_pk(id: 1) { id } }
        query Read($id: bigint!) { task_by_pk(id: $id) { title } }
    """
    read = urlencode({"query": document, "operationName": "Read",
                      "variables": json.dumps({"id": "1"})})
    result = request(port, f"/v1/graphql?{read}", headers=member_headers(1))
    assert result == {"data": {"task_by_pk": {"title": "Plan"}}}, result

    write = urlencode({"query": document, "operationName": "Write"})
    for path, status in (
        (f"/v1/graphql?{write}", 405),
        ("/v1/graphql?query=%!", 400),
        ("/v1/graphql?query=a&%71uery=b", 400),
        ("/v1/graphql?query=a&variables=%5B%5D", 400),
    ):
        try:
            request(port, path, headers=ADMIN_HEADERS)
        except HTTPError as error:
            with error:
                assert error.code == status and json.load(error)["errors"], error
                assert error.headers["Cache-Control"] == "no-store", error.headers
                if status == 405:
                    assert "POST" in error.headers["Allow"], error.headers
        else:
            raise AssertionError(f"GraphQL GET succeeded, expected HTTP {status}")

    # The selected mutation did not run.
    result = request(port, f"/v1/graphql?{read}", headers=ADMIN_HEADERS)
    assert result == {"data": {"task_by_pk": {"title": "Plan"}}}, result


def verify_post_transport(port):
    path = "/v1/graphql"
    delete = {"query": "mutation { delete_task_by_pk(id: 1) { id } }"}
    for method, media_type, status in (
        ("PUT", "application/json", 405),
        ("POST", "text/plain", 415),
        ("POST", "application/json; charset=latin1", 415),
    ):
        headers = {**ADMIN_HEADERS, "Content-Type": media_type}
        try:
            request(port, path, delete, headers, method=method)
        except HTTPError as error:
            with error:
                assert error.code == status and json.load(error)["errors"], error
                if status == 405:
                    assert error.headers["Allow"] == "GET, POST, OPTIONS", error.headers
        else:
            raise AssertionError(f"{method} {media_type} succeeded, expected HTTP {status}")

    headers = {**ADMIN_HEADERS, "Content-Type": 'Application/JSON; charset="UTF-8"'}
    result = request(port, path, {"query": "{ task_by_pk(id: 1) { id } }"}, headers)
    assert result == {"data": {"task_by_pk": {"id": 1}}}, result


def verify_anonymous(port):
    path = "/v1/graphql"
    read = {"query": "{ project { id name } }"}
    assert request(port, path, read) == {"data": {"project": [{"id": 1, "name": "Release"}]}}
    denied = request(port, path, {"query": "{ task { id } }"})
    assert denied.get("errors") and denied.get("data") is None, denied
    denied = request(port, path, {"query": "mutation { delete_project_by_pk(id: 1) { id } }"})
    assert denied.get("errors") and denied.get("data") is None, denied
    assert request(port, path, read) == {"data": {"project": [{"id": 1, "name": "Release"}]}}
    for headers in (
        {"x-hasura-admin-secret": "wrong"},
        {"x-hasura-role": "admin"},
        {"Authorization": "Bearer invalid"},
    ):
        try:
            request(port, path, read, headers)
        except HTTPError as error:
            with error:
                assert error.code == 401 and json.load(error)["errors"], error
        else:
            raise AssertionError("Invalid credentials fell back to the anonymous role")


def verify_response_media(port):
    graphql_media = "application/graphql-response+json"
    json_media = "application/json"
    for accept, selected in (
        (graphql_media, graphql_media),
        (f"{json_media};q=0.8, {graphql_media};q=0.5", json_media),
        (f"{json_media};q=0, */*", graphql_media),
        ("application/*", json_media),
    ):
        result = request(
            port, "/v1/graphql", {"query": "{ task_by_pk(id: 1) { title } }"},
            {**ADMIN_HEADERS, "Accept": accept}, expect_media=selected,
        )
        assert result == {"data": {"task_by_pk": {"title": "Plan"}}}, result

    for accept, query, status in (
        (graphql_media, "{", 400),
        (graphql_media, "{ task { unknown_column } }", 422),
        ("text/html", "{ task { title } }", 406),
    ):
        try:
            request(port, "/v1/graphql", {"query": query}, {**ADMIN_HEADERS, "Accept": accept})
        except HTTPError as error:
            with error:
                assert error.code == status and json.load(error)["errors"], error
                if status != 406:
                    assert error.headers.get_content_type() == graphql_media, error.headers
        else:
            raise AssertionError(f"GraphQL request succeeded, expected HTTP {status}")

    legacy = request(port, "/v1/graphql", {"query": "{"}, ADMIN_HEADERS, expect_media=json_media)
    assert legacy.get("errors"), legacy


def status_of(port, path, headers=None, method=None, payload=None):
    body = None if payload is None else json.dumps(payload).encode()
    req = Request(f"http://127.0.0.1:{port}{path}", body,
                  {"Content-Type": "application/json", **(headers or {})}, method=method)
    try:
        with urlopen(req, timeout=6) as response:
            return response.status, response.headers
    except HTTPError as error:
        with error:
            return error.code, error.headers


def verify_isolation(public, management):
    for path, method in (("/metrics", None), ("/revision", None), ("/explain", "POST")):
        status, _ = status_of(public, path, ADMIN_HEADERS, method, {} if method else None)
        assert status == 404, (path, status)
    probe = {"query": "{ __typename }"}
    assert status_of(management, "/v1/graphql", ADMIN_HEADERS, payload=probe)[0] == 404
    assert status_of(management, "/metrics")[0] == 200
    assert status_of(management, "/revision")[0] == 401
    # NDC was served here once.
    for path, method in (("/schema", None), ("/capabilities", None), ("/query", "POST"), ("/mutation", "POST")):
        for listener in (public, management):
            assert status_of(listener, path, ADMIN_HEADERS, method, {} if method else None)[0] == 404, path


def verify_origins(port):
    probe = {"query": "{ __typename }"}
    for origin in ("https://evil.test", "null", "http://localhost:5173",
                   "https://app.example.com.evil.test"):
        for method, payload in (("POST", probe), ("OPTIONS", None)):
            status, headers = status_of(port, "/v1/graphql", {**ADMIN_HEADERS, "Origin": origin}, method, payload)
            assert status == 403 and headers["Access-Control-Allow-Origin"] is None, (origin, status)
    allowed = "https://app.example.com"
    for method, payload, expected in (("POST", probe, 200), ("OPTIONS", None, 204)):
        status, headers = status_of(port, "/v1/graphql", {**ADMIN_HEADERS, "Origin": allowed}, method, payload)
        assert status == expected, status
        assert headers["Access-Control-Allow-Origin"] == allowed, headers
    assert status_of(port, "/v1/graphql", ADMIN_HEADERS, payload=probe)[1]["Access-Control-Allow-Origin"] is None


def verify_startup_matrix(env, snapshot):
    """Every unsafe configuration exits before listening."""
    base = dict(env, PG_GQL_SCHEMA_FILE=str(snapshot), PG_GQL_LISTEN_PORT="0")
    for name in ("PG_GQL_ADMIN_SECRET", "PG_GQL_UNAUTHORIZED_ROLE", "PG_GQL_METADATA_FILE"):
        base.pop(name, None)
    for name in [key for key in base if key.startswith("PG_GQL_JWT_")]:
        base.pop(name)
    safe = {"PG_GQL_ADMIN_SECRET": "snapshot-e2e-admin"}
    cases = (
        ("UnconfiguredAuthentication", {}),
        ("EmptyAdminSecret", {"PG_GQL_ADMIN_SECRET": ""}),
        ("DevModeRequiresLoopbackListener", {"PG_GQL_DEV_MODE": "true", "PG_GQL_LISTEN_HOST": "0.0.0.0"}),
        ("InvalidDevMode", {**safe, "PG_GQL_DEV_MODE": "1"}),
        ("DevModeWithCredentials", {**safe, "PG_GQL_DEV_MODE": "true"}),
        ("InvalidCorsOrigin", {**safe, "PG_GQL_CORS_ORIGINS": "*"}),
        ("ManagementListenerRequiresAdminSecret", {
            "PG_GQL_DEV_MODE": "true", "PG_GQL_MANAGEMENT_PORT": "0",
            "PG_GQL_MANAGEMENT_HOST": "0.0.0.0"}),
        ("RemoteDatabaseRequiresVerifyFull", {
            **safe, "PG_GQL_DB_HOST": "db.invalid", "PG_GQL_DB_SSLMODE": "require"}),
        ("RemoteDatabaseRequiresRootCertificate", {
            **safe, "PG_GQL_DB_HOST": "db.invalid", "PG_GQL_DB_SSLMODE": "verify-full",
            "PG_GQL_DB_SSLROOTCERT": ""}),
    )
    for error, overrides in cases:
        result = subprocess.run([SERVER], env={**base, **overrides}, stderr=subprocess.PIPE,
                                text=True, timeout=10)
        assert result.returncode != 0 and error in result.stderr, (error, result.stderr[-400:])


def verify_dev_mode(env, snapshot):
    """Explicit local development: no credentials, loopback names and pages only."""
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    env = dict(env, PG_GQL_SCHEMA_FILE=str(snapshot), PG_GQL_LISTEN_PORT=str(port), PG_GQL_DEV_MODE="true")
    # Roles require credentials, so dev mode serves the same tables without them.
    metadata = json.loads(Path(env["PG_GQL_METADATA_FILE"]).read_text())
    local = snapshot.with_name("metadata-dev.json")
    local.write_text(json.dumps(dict(metadata, roles=[])))
    env["PG_GQL_METADATA_FILE"] = str(local)
    for name in ("PG_GQL_ADMIN_SECRET", "PG_GQL_UNAUTHORIZED_ROLE"):
        env.pop(name, None)
    for name in [key for key in env if key.startswith("PG_GQL_JWT_")]:
        env.pop(name)
    process = subprocess.Popen([SERVER], env=env)
    try:
        deadline = time.monotonic() + 10
        while True:
            try:
                request(port, "/healthz")
                break
            except URLError:
                assert process.poll() is None and time.monotonic() < deadline, "dev server not ready"
                time.sleep(0.05)
        probe = {"query": "{ __typename }"}
        assert status_of(port, "/v1/graphql", payload=probe)[0] == 200
        assert status_of(port, "/v1/graphql", {"Origin": "http://localhost:5173"}, payload=probe)[0] == 200
        assert status_of(port, "/v1/graphql", {"Origin": "https://evil.test"}, payload=probe)[0] == 403
        assert status_of(port, "/v1/graphql", {"Host": f"rebound.evil.test:{port}"}, payload=probe)[0] == 403
        assert status_of(port, "/metrics")[0] == 404
    finally:
        process.terminate()
        process.wait(timeout=5)


def verify_redaction(env, snapshot, db, log_path):
    """No request, row or credential value reaches the log; failures correlate."""
    marker = "SECRETMARKER"
    sql(db, f"""
        CREATE FUNCTION leak_probe() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            RAISE NOTICE '%', NEW.title;
            RAISE WARNING '%', NEW.title;
            RETURN NEW;
        END $$;
        CREATE TRIGGER leak_probe BEFORE INSERT ON task FOR EACH ROW EXECUTE FUNCTION leak_probe();
    """)
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    env = dict(env, PG_GQL_SCHEMA_FILE=str(snapshot), PG_GQL_LISTEN_PORT=str(port))
    trace = "4bf92f3577b34da6a3ce929d0e0e4736"
    traced = {**ADMIN_HEADERS, "traceparent": f"00-{trace}-00f067aa0ba902b7-01"}
    with open(log_path, "w") as log:
        process = subprocess.Popen([SERVER], env=env, stdout=log, stderr=log)
        try:
            deadline = time.monotonic() + 10
            while True:
                try:
                    request(port, "/healthz")
                    break
                except URLError:
                    assert process.poll() is None and time.monotonic() < deadline, "server not ready"
                    time.sleep(0.05)
            # A missing parent row: PostgreSQL's detail quotes the key and row.
            status, headers = status_of(port, "/v1/graphql", traced, payload={"query":
                'mutation { insert_task(objects: [{id: 424242, project_id: 909090909, title: "%s"}]) { affected_rows } }' % marker})
            assert status == 200 and headers["x-request-id"] == trace, (status, headers)
            _, headers = status_of(port, "/v1/graphql", {"x-hasura-admin-secret": marker, "traceparent": marker},
                                   payload={"query": "{ __typename }"})
            assert len(headers["x-request-id"]) == 32, headers
            status_of(port, "/v1/graphql", {"Authorization": f"Bearer {marker}"}, payload={"query": "{ __typename }"})
            status_of(port, "/v1/graphql", ADMIN_HEADERS, payload={"query": "{ %s }" % marker})
        finally:
            process.terminate()
            process.wait(timeout=5)
            sql(db, "DROP TRIGGER leak_probe ON task; DROP FUNCTION leak_probe();")
    text = Path(log_path).read_text()
    assert f"postgres error trace={trace} sqlstate=23503" in text, text
    assert f"graphql request failed trace={trace}" in text, text
    for secret in (marker, "909090909", "424242", "snapshot-e2e-admin", "Key ("):
        assert secret not in text, (secret, text)


def verify_limits(port):
    """Hostile but small documents are refused, and the next request succeeds."""
    bomb = "{ task { ...F0 } } " + " ".join(
        f"fragment F{i} on task {{ ...F{i + 1} ...F{i + 1} }}" for i in range(30)
    ) + " fragment F30 on task { id }"
    for query in (bomb, "{" * 30_000, "{ task(where: " + "[" * 30_000,
                  "{ " + " ".join(f"r{i}: task {{ id }}" for i in range(65)) + " }"):
        started = time.monotonic()
        response = request(port, "/v1/graphql", {"query": query}, ADMIN_HEADERS)
        assert response["errors"] and time.monotonic() - started < 2, response
        assert request(port, "/v1/graphql", {"query": "{ __typename }"}, ADMIN_HEADERS)["data"]


def verify_request_budgets(env, snapshot, db):
    """A request has one deadline and a row budget, and leaves no partial write."""
    env = dict(env, PG_GQL_REQUEST_TIMEOUT_MS="700", PG_GQL_MAX_ROWS="2", PG_GQL_MAX_WRITTEN_ROWS="2")
    sql(db, """
        CREATE FUNCTION slow_probe() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN PERFORM pg_sleep(0.5); RETURN NEW; END $$;
        CREATE TRIGGER slow_probe BEFORE INSERT ON task FOR EACH ROW
            WHEN (NEW.title LIKE 'slow%') EXECUTE FUNCTION slow_probe();""")
    count = "SELECT count(*) FROM task"
    before = sql(db, count)

    def insert(*ids, title):
        objects = ",".join(
            f'{{id: {i}, project_id: 1, title: "{title}", secret: "s"}}' for i in ids)
        return f"mutation {{ insert_task(objects: [{objects}]) {{ affected_rows }} }}"

    try:
        with serve(env, snapshot) as graphql:
            # Each root field fits the deadline alone; the two together do not.
            two = ("mutation {"
                   ' a: insert_task(objects: [{id: 910001, project_id: 1, title: "slow", secret: "s"}]) { affected_rows }'
                   ' b: insert_task(objects: [{id: 910002, project_id: 1, title: "slow", secret: "s"}]) { affected_rows } }')
            for document in (two, insert(910003, 910004, 910005, title="many")):
                started = time.monotonic()
                response = graphql(document)
                assert response.get("errors") and time.monotonic() - started < 2, response
                assert graphql("{ task(limit: 1) { id } }")["data"]["task"]
            # Root fields share the request's row budget.
            roots = " ".join(f"r{i}: task(limit: 1) {{ id }}" for i in range(3))
            assert graphql(f"{{ {roots} }}")["errors"]
            time.sleep(1)
            assert sql(db, count) == before
    finally:
        sql(db, "DROP TRIGGER slow_probe ON task; DROP FUNCTION slow_probe()")


class Embedded:
    """The C library, loaded as a foreign host would load it."""

    def __init__(self, db, metadata):
        suffix = "dylib" if sys.platform == "darwin" else "so"
        lib = self.lib = ctypes.CDLL(str(SERVER.parents[1] / "lib" / f"libpg_gql.{suffix}"))
        handle, text = ctypes.c_void_p, ctypes.c_char_p
        lib.pg_gql_connect.restype = lib.pg_gql_load_project.restype = handle
        lib.pg_gql_query_graphql_as.restype = lib.pg_gql_mutate_graphql_as.restype = handle
        lib.pg_gql_last_error.restype = lib.pg_gql_result_json.restype = text
        lib.pg_gql_connect.argtypes = [text, ctypes.c_uint16, text, text, text]
        lib.pg_gql_load_project.argtypes = [handle, text]
        lib.pg_gql_query_graphql_as.argtypes = lib.pg_gql_mutate_graphql_as.argtypes = [handle, handle, text, text, text]
        lib.pg_gql_result_json.argtypes = lib.pg_gql_free_result.argtypes = [handle]
        lib.pg_gql_close.argtypes = lib.pg_gql_free_schema.argtypes = [handle]
        self.connection = lib.pg_gql_connect(
            db["HOST"].encode(), int(db["PORT"]), db["USER"].encode(),
            db["PASSWORD"].encode(), db["DATABASE"].encode())
        assert self.connection, lib.pg_gql_last_error()
        self.schema = lib.pg_gql_load_project(self.connection, metadata)
        assert self.schema, lib.pg_gql_last_error()

    def run(self, function, role, claims, document):
        """The decoded result, or None when the library refused the request."""
        result = getattr(self.lib, function)(
            self.connection, self.schema, role.encode(), json.dumps(claims).encode(), document.encode())
        if not result:
            return None
        try:
            return json.loads(self.lib.pg_gql_result_json(result))
        finally:
            self.lib.pg_gql_free_result(result)

    def close(self):
        self.lib.pg_gql_free_schema(self.schema)
        self.lib.pg_gql_close(self.connection)


def verify_embedded(env, snapshot, db):
    """HTTP and C give one role the same rows, writes and denials."""
    actor = "9223372036854775807"
    member = {"x-hasura-project-id": "1", "x-hasura-actor-id": actor}
    analyst = {"x-hasura-project-id": "2", "x-hasura-actor-id": actor}

    def state():
        return sql(db, "SELECT coalesce(json_agg(t ORDER BY id), '[]') FROM task t")

    library = Embedded(db, Path(env["PG_GQL_METADATA_FILE"]).read_bytes())
    try:
        with serve(env, snapshot) as graphql:
            reads = (("member", member, 1, "task", "{ task(order_by: {id: asc}) { id title } }"),
                     ("analyst", analyst, 2, "archived_tasks", "{ archived_tasks(order_by: {id: asc}) { id label } }"))
            for role, claims, project, root, document in reads:
                expected = graphql(document, member_headers(project, role=role))["data"][root]
                got = library.run("pg_gql_query_graphql_as", role, claims, document)
                rows = (got[0] if isinstance(got, list) else got)["rows"]
                assert expected and rows == expected, (role, expected, got)

            writes = (
                ("insert_task", 'mutation { insert_task(objects: [{id: 7001, title: "Embedded"}]) '
                                "{ affected_rows returning { id title } } }"),
                ("update_task", 'mutation { update_task(where: {id: {_eq: 7001}}, _set: {title: "Renamed"}) '
                                "{ affected_rows returning { id title } } }"),
            )
            transcripts = []
            for transport in ("http", "c"):
                transcript = []
                for root, document in writes:
                    if transport == "http":
                        transcript.append(graphql(document, member_headers(1))["data"][root])
                    else:
                        got = library.run("pg_gql_mutate_graphql_as", "member", member, document)
                        transcript.append(got["operation_results"][0])
                    transcript.append(state())
                sql(db, "DELETE FROM task WHERE id = 7001")
                transcripts.append(transcript)
            assert transcripts[0] == transcripts[1], transcripts
            assert transcripts[0][0]["affected_rows"] == 1, transcripts

            denied = (
                ("query", "{ task { budget } }"),
                ("query", "{ task(order_by: {project_id: asc}) { id } }"),
                ("query", "{ project { id } }"),
                ("mutation", "mutation { delete_task_by_pk(id: 1) { id } }"),
                ("mutation", 'mutation { insert_task(objects: [{id: 7002, title: "x", source: "admin"}]) { affected_rows } }'),
                ("mutation", 'mutation { insert_task(objects: [{id: 7002, title: "x", ready: false}]) { affected_rows } }'),
                # A denied second root must also stop the permitted first one.
                ("mutation", 'mutation { a: insert_task(objects: [{id: 7002, title: "x"}]) { affected_rows } '
                             "b: delete_task_by_pk(id: 1) { id } }"),
            )
            before = state()
            for kind, document in denied:
                response = graphql(document, member_headers(1))
                assert response["errors"] and response.get("data") is None, (document, response)
                function = "pg_gql_query_graphql_as" if kind == "query" else "pg_gql_mutate_graphql_as"
                assert library.run(function, "member", member, document) is None, document
                assert state() == before, document
    finally:
        library.close()


def verify_analyst(graphql):
    headers = member_headers(1, role="analyst")

    def analyst(query):
        return graphql(query, headers)

    expect(analyst, """
        { task_aggregate { aggregate { count sum { id } } } }
    """, {"task_aggregate": {"aggregate": {"count": 1, "sum": {"id": "2"}}}})
    archived = graphql("{ archived_tasks { id label } }", member_headers(2, role="analyst"))
    assert archived == {"data": {"archived_tasks": [{"id": 1, "label": "Updated"}]}}, archived
    # A column outside the grant cannot be used to order rows either.
    ordered = graphql("{ task(order_by: {project_id: asc}) { id } }", member_headers(1))
    assert ordered.get("data") is None and ordered["errors"], ordered
    hidden = analyst("{ archived_tasks { id } }")
    assert hidden == {"data": {"archived_tasks": []}}, hidden
    result = analyst("{ task_aggregate { aggregate { sum { budget } } } }")
    assert result.get("errors") and result.get("data") is None, result


def verify_member(graphql):
    headers = member_headers(1)

    def member(query):
        return graphql(query, headers)

    assert {"project_id", "visible", "archived_at"}.isdisjoint(task_fields(member))
    result = member("{ task_aggregate { aggregate { count } } }")
    assert result.get("errors") and result.get("data") is None, result
    expect(member, "{ task(order_by: {id: asc}) { id title } }", {
        "task": [{"id": 2, "title": "Verify"}],
    })
    result = graphql("{ task { id } }", {
        **headers, "x-hasura-project-id": "2",
    })
    assert result == {"data": {"task": [{"id": 2}]}}, result
    expect(member, """
        mutation {
            update_task(where: {}, _set: {title: "Verified"}) { affected_rows }
        }
    """, {"update_task": {"affected_rows": 1}})
    expect(graphql, "{ task_by_pk(id: 2) { updated_by update_source } }", {
        "task_by_pk": {"updated_by": "9223372036854775807", "update_source": "member"},
    })
    for query in (
        'mutation { update_task_by_pk(pk_columns: {id: 2}, _set: {updated_by: "forged"}) { id } }',
        """
        mutation {
            insert_task(objects: [{id: 2, title: "Verified"}],
                        on_conflict: {constraint: task_pkey, update_columns: [updated_by]}) {
                affected_rows
            }
        }
        """,
    ):
        denied = member(query)
        assert denied.get("errors") and denied.get("data") is None, denied
    upsert = """
        mutation {
            insert_task(objects: [{id: 2, title: "Verified"}],
                        on_conflict: {constraint: task_pkey, update_columns: [title]}) {
                returning { id }
            }
        }
    """
    changed = graphql(upsert, {**member_headers(1, actor="77"), "x-hasura-actor-id": "unsigned"})
    assert changed == {"data": {"insert_task": {"returning": [{"id": 2}]}}}, changed
    expect(member, """
        mutation {
            update_task_by_pk(pk_columns: {id: "9223372036854775807"}, _set: {title: "Hidden"}) { id }
        }
    """, {"update_task_by_pk": None})

    for task_id in (4, 5):
        expect(member, f"""
            mutation {{
                update_task_by_pk(pk_columns: {{id: {task_id}}}, _set: {{title: "Hidden"}}) {{ id }}
            }}
        """, {"update_task_by_pk": None})
    result = member("""
        mutation {
            update_task_by_pk(pk_columns: {id: 2}, _set: {title: "Hide"}) { id }
        }
    """)
    assert result.get("errors") and result.get("data") is None, result

    retired = member("""
        mutation {
            update_task_by_pk(pk_columns: {id: 2}, _set: {title: "Retired"}) { id }
        }
    """)
    assert retired["errors"][0]["extensions"]["code"] == "permission-error", retired
    for query in (
        'mutation { insert_task(objects: [{id: 6, title: "Blocked", ready: false}]) { affected_rows } }',
        'mutation { update_task_by_pk(pk_columns: {id: 2}, _set: {editable: false}) { id } }',
        """
        mutation {
            insert_task(objects: [{id: 2, title: "Blocked", editable: false}],
                        on_conflict: {constraint: task_pkey, update_columns: [title, editable]}) {
                affected_rows
            }
        }
        """,
    ):
        result = member(query)
        assert result["errors"][0]["extensions"]["code"] == "permission-error", result
    denied = member("""
        mutation {
            insert_task(objects: [{id: 6, title: "Forged", source: "admin"}]) {
                affected_rows
            }
        }
    """)
    assert denied.get("errors") and denied.get("data") is None, denied
    insert = """
        mutation {
            insert_task(objects: [{id: 6, title: "Accepted"}, {id: 7, title: "Also accepted"}]) {
                returning { id }
            }
        }
    """
    for actor, words in ((None, 'missing session variable: "x-hasura-actor-id"'), ("invalid", 'invalid input syntax for type bigint: "invalid"')):
        result = graphql(insert, {**member_headers(1, actor=actor), "x-hasura-actor-id": "123"})
        assert result["errors"][0]["message"] == words, result
    accepted = graphql(insert, {**headers, "x-hasura-actor-id": "123"})
    assert accepted == {"data": {"insert_task": {"returning": [{"id": 6}, {"id": 7}]}}}, accepted


def verify_claim_lists(graphql):
    query = "{ project(order_by: {id: asc}) { id } }"
    for projects, ids in ((["2", 8], [2, 8]), ("[2, 8]", [2, 8]), ([], [])):
        headers = member_headers(99, role="list_reader", projects=projects)
        result = graphql(query, {**headers, "x-hasura-project-ids": "[1]"})
        assert result == {"data": {"project": [{"id": value} for value in ids]}}, result

    for projects, words in ((None, 'missing session variable: "x-hasura-project-ids"'), (["2", "invalid"], 'invalid input syntax for type bigint: "invalid"'), ([2, True], "a session variable is not what its column holds")):
        headers = member_headers(99, role="list_reader", projects=projects)
        result = graphql(query, {**headers, "x-hasura-project-ids": "[1]"})
        assert result["errors"][0]["message"] == words, result


def verify_shared_writes(graphql):
    headers = member_headers(99, role="project_editor")

    def editor(query):
        return graphql(query, headers)

    expect(editor, "{ project { id name } }", {"project": [{"id": 1, "name": "Release"}]})
    expect(editor, """
        mutation { update_project(where: {}, _set: {name: "Published"}) { affected_rows } }
    """, {"update_project": {"affected_rows": 1}})
    expect(editor, "mutation { delete_project_by_pk(id: 2) { id } }",
           {"delete_project_by_pk": None})
    for query in (
        'mutation { insert_project(objects: {id: 3, name: "Blocked", is_open: false}) { affected_rows } }',
        'mutation { update_project_by_pk(pk_columns: {id: 1}, _set: {is_open: false}) { id } }',
    ):
        result = editor(query)
        assert result["errors"][0]["extensions"]["code"] == "permission-error", result
    expect(editor, """
        mutation {
            draft: insert_project_one(object: {id: 3, name: "Draft"}) {
                key: id
                name
                __typename
            }
        }
    """, {"draft": {"key": 3, "name": "Draft", "__typename": "project"}})
    expect(editor, """
        mutation {
            insert_project_one(object: {id: 3, name: "Ignored"},
                               on_conflict: {constraint: project_pkey, update_columns: []}) {
                id
            }
        }
    """, {"insert_project_one": None})
    expect(editor, "{ project_by_pk(id: 3) { name } }",
           {"project_by_pk": {"name": "Draft"}})
    expect(editor, "mutation { delete_project_by_pk(id: 3) { id } }",
           {"delete_project_by_pk": {"id": 3}})


def main():
    with temporary_database() as db, tempfile.TemporaryDirectory() as directory:
        snapshot = Path(directory) / "schema.json"
        metadata = Path(directory) / "metadata.json"
        metadata.write_text(json.dumps({
            "version": 1, "tables": ["project", "task", "archive_task", "archive.task"],
            "collection_names": {"archive.task": "archived_tasks"},
            "roles": [{"name": "member", "select": [{
                "collection": "task", "columns": ["id", "title"],
                "owner": {"column": "project_id", "claim": "x-hasura-project-id"},
                "insert_columns": ["id", "title", "ready", "editable"],
                "update_columns": ["title", "editable"],
                "update_presets": {"update_source": "member"},
                "update_session_presets": {"updated_by": "x-hasura-actor-id"},
                "insert_predicate": {"ready": {"_eq": True}},
                "insert_presets": {"source": "member"},
                "insert_session_presets": {"created_by": "x-hasura-actor-id"},
                "update_predicate": {"editable": {"_eq": True}},
                "predicate": {"_and": [
                    {"visible": {"_eq": True}, "archived_at": {"_is_null": True}},
                    {"project": {"is_open": {"_eq": True}}},
                    {"_not": {"title": {"_eq": "Retired"}}},
                    {"_or": [
                        {"source": {"_in": ["manual", "import"]}},
                        {"created_by": {"_in": [{"session": "x-hasura-actor-id"}]}},
                    ]},
                ]},
            }]}, {"name": "analyst", "select": [{
                "collection": "task", "columns": ["id"],
                "owner": {"column": "project_id", "claim": "x-hasura-project-id"},
                "allow_aggregates": True,
                "predicate": {"_and": [
                    {"visible": {"_eq": True}, "archived_at": {"_is_null": True}},
                    {"project": {"is_open": {"_eq": True}}},
                    {"_not": {"title": {"_eq": "Retired"}}},
                    {"_or": [
                        {"source": {"_in": ["manual", "import"]}},
                        {"created_by": {"_in": [{"session": "x-hasura-actor-id"}]}},
                    ]},
                ]},
            }, {
                "collection": "archived_tasks", "columns": ["id", "label"],
                "owner": {"column": "project_id", "claim": "x-hasura-project-id"},
            }]}, {"name": "project_editor", "select": [{
                "collection": "project", "columns": ["id", "name"],
                "insert_columns": ["id", "name", "is_open"],
                "update_columns": ["name", "is_open"],
                "allow_delete": True,
                "predicate": {"is_open": {"_eq": True}, "name": {"_nin": ["Read-only"]}},
            }]}, {"name": "list_reader", "select": [{
                "collection": "project", "columns": ["id"],
                "predicate": {"id": {"_in": {"session": "x-hasura-project-ids"}}},
            }]}, {"name": "anonymous_reader", "select": [{
                "collection": "project", "columns": ["id", "name"],
                "predicate": {"is_open": {"_eq": True}, "name": {"_nin": ["Read-only"]}},
            }]}],
        }))
        env = dict(server_env(db), PG_GQL_METADATA_FILE=str(metadata),
                   PG_GQL_ADMIN_SECRET=ADMIN_HEADERS["x-hasura-admin-secret"],
                   PG_GQL_JWT_HS256_KEY=JWT_KEY, PG_GQL_JWT_ISSUER="snapshot-e2e",
                   PG_GQL_JWT_AUDIENCE="snapshot-e2e",
                   PG_GQL_UNAUTHORIZED_ROLE="anonymous_reader")
        sql(db, """
            CREATE TABLE project (
                id bigint PRIMARY KEY, name text NOT NULL, is_open boolean NOT NULL DEFAULT true
            );
            CREATE TABLE task (
                id bigint PRIMARY KEY,
                project_id bigint NOT NULL REFERENCES project(id),
                title text NOT NULL,
                budget numeric NOT NULL DEFAULT 0,
                visible boolean NOT NULL DEFAULT true,
                archived_at timestamp,
                ready boolean NOT NULL DEFAULT true,
                editable boolean NOT NULL DEFAULT true,
                source text NOT NULL DEFAULT 'manual',
                created_by bigint,
                updated_by text,
                update_source text
            );
            CREATE TABLE public.archive_task (id integer PRIMARY KEY);
            CREATE SCHEMA archive;
            CREATE TABLE archive.task (
                id bigint PRIMARY KEY,
                project_id bigint NOT NULL REFERENCES public.project(id),
                label text NOT NULL
            );
        """)
        sql(db, """
            INSERT INTO project VALUES (1, 'Release', true), (2, 'Other', false), (8, 'Read-only', true);
            INSERT INTO task(id, project_id, title) VALUES (1, 1, 'Plan');
            INSERT INTO archive.task VALUES (1, 2, 'Archived');
        """)
        export(env, snapshot)

        # Accept TCP handshakes without answering the PostgreSQL startup exchange.
        with socket.socket() as unavailable:
            unavailable.bind(("127.0.0.1", 0))
            unavailable.listen()
            offline_env = dict(env, PG_GQL_DB_HOST="127.0.0.1",
                               PG_GQL_DB_PORT=str(unavailable.getsockname()[1]),
                               PG_GQL_DB_CONNECT_TIMEOUT_SECONDS="2")
            with serve(offline_env, snapshot, database_ready=False) as graphql:
                # With the database unreachable, a plan error proves no lease was taken.
                for query in ("{ task { title } task_missing: task(where: {nope: {_eq: 1}}) { id } }",
                              'mutation { insert_task(objects: [{id: 1, nope: 1}]) { affected_rows } }'):
                    rejected = graphql(query)
                    assert "data" not in rejected or rejected["data"] is None, rejected
                    assert "connection" not in rejected["errors"][0]["message"], rejected
                assert "title" in task_fields(graphql)
                failure = graphql("{ task { id } }")
                assert failure["errors"][0]["message"] == "no database connection available", failure
                assert "title" in task_fields(graphql)

        limited = dict(env, PG_GQL_HTTP_WORKERS="1", PG_GQL_HTTP_QUEUE_CAPACITY="1",
                       PG_GQL_HTTP_IDLE_TIMEOUT_SECONDS="1", PG_GQL_HTTP_READ_TIMEOUT_SECONDS="1",
                       PG_GQL_HTTP_WRITE_TIMEOUT_SECONDS="1",
                       PG_GQL_HTTP_MAX_REQUESTS_PER_CONNECTION="3")
        sql(db, "UPDATE archive.task SET label = repeat('x', 8388608) WHERE id = 1")
        with serve(limited, snapshot, verify_workers=True) as graphql:
            expect(graphql, "{ task { title } }", {"task": [{"title": "Plan"}]})

        sql(db, "UPDATE archive.task SET label = 'Archived' WHERE id = 1")

        with serve(env, snapshot) as graphql:
            verify_directives(graphql)
            expect(graphql, """
                {
                    task_by_pk(id: 1) { title project { name } }
                    archived_tasks_by_pk(id: 1) { label project { name } }
                }
            """, {
                "task_by_pk": {"title": "Plan", "project": {"name": "Release"}},
                "archived_tasks_by_pk": {"label": "Archived", "project": {"name": "Other"}},
            })
            expect(graphql, """
                mutation {
                    update_archived_tasks_by_pk(pk_columns: {id: 1}, _set: {label: "Updated"}) {
                        label
                    }
                }
            """, {"update_archived_tasks_by_pk": {"label": "Updated"}})
            expect(graphql, """
                mutation {
                    insert_task(objects: [{id: 2, project_id: 1, title: "Verify", budget: "12345678901234567890.000000000000000001"}]) {
                        affected_rows
                        returning { budget }
                    }
                }
            """, {"insert_task": {"affected_rows": 1, "returning": [
                {"budget": "12345678901234567890.000000000000000001"},
            ]}})
            sql(db, "ALTER TABLE task ADD COLUMN priority integer NOT NULL DEFAULT 0")
            assert "priority" not in task_fields(graphql)

        export(env, snapshot)
        verify_startup_matrix(env, snapshot)
        verify_dev_mode(env, snapshot)
        verify_embedded(env, snapshot, db)
        verify_request_budgets(env, snapshot, db)
        verify_redaction(env, snapshot, db, Path(directory) / "server.log")
        with serve(dict(env, PG_GQL_MANAGEMENT_HOST="0.0.0.0"), snapshot) as graphql:
            exposed = next(reversed(MANAGEMENT.values()))
            assert status_of(exposed, "/metrics")[0] == 401
            assert status_of(exposed, "/metrics", ADMIN_HEADERS)[0] == 200
        with serve(dict(env, PG_GQL_CORS_ORIGINS="https://app.example.com"), snapshot, verify_http=True) as graphql:
            assert "priority" in task_fields(graphql)
            expect(graphql, """
                mutation {
                    update_task_by_pk(pk_columns: {id: 2}, _inc: {priority: 3}) {
                        id priority
                    }
                }
            """, {"update_task_by_pk": {"id": 2, "priority": 3}})
            expect(graphql, """
                { task(where: {priority: {_gt: 0}}) { title priority } }
            """, {"task": [{"title": "Verify", "priority": 3}]})
            expect(graphql, "mutation { delete_task_by_pk(id: 1) { id } }",
                   {"delete_task_by_pk": {"id": 1}})
            sql(db, "INSERT INTO task(id, project_id, title) VALUES (9223372036854775807, 2, 'Private')")
            expect(graphql, '{ task_by_pk(id: "9223372036854775807") { id } }',
                   {"task_by_pk": {"id": 9223372036854775807}})
            expect(graphql, """
                mutation {
                    update_task_by_pk(pk_columns: {id: 2}, _inc: {budget: "0.000000000000000002"}) {
                        budget
                    }
                }
            """, {"update_task_by_pk": {"budget": "12345678901234567890.000000000000000003"}})
            expect(graphql, """
                {
                    task_aggregate(where: {budget: {_gt: "1"}}) {
                        nodes { budget }
                        aggregate { sum { budget } }
                    }
                }
            """, {"task_aggregate": {
                "nodes": [{"budget": "12345678901234567890.000000000000000003"}],
                "aggregate": {"sum": {"budget": "12345678901234567890.000000000000000003"}},
            }})
            expect(graphql, """
                {
                    task_aggregate {
                        aggregate { sum { id priority } }
                    }
                    __type(name: "task_sum_fields") {
                        fields { name type { name } }
                    }
                }
            """, {
                "task_aggregate": {"aggregate": {
                    "sum": {"id": "9223372036854775809", "priority": 3},
                }},
                "__type": {"fields": [
                    {"name": "id", "type": {"name": "numeric"}},
                    {"name": "project_id", "type": {"name": "numeric"}},
                    {"name": "budget", "type": {"name": "numeric"}},
                    {"name": "created_by", "type": {"name": "numeric"}},
                    {"name": "priority", "type": {"name": "Int"}},
                ]},
            })
            deviation, variance = sql(
                db, "SELECT stddev_pop(priority), var_samp(priority) FROM task"
            ).split("|")
            expect(graphql, """
                {
                    task_aggregate {
                        aggregate { stddev_pop { priority } var_samp { priority } }
                    }
                    single: task_aggregate(where: {id: {_eq: 2}}) {
                        aggregate { stddev_samp { priority } }
                    }
                    empty: task_aggregate(where: {id: {_eq: 0}}) {
                        aggregate { var_pop { priority } }
                    }
                }
            """, {
                "task_aggregate": {"aggregate": {
                    "stddev_pop": {"priority": float(deviation)},
                    "var_samp": {"priority": float(variance)},
                }},
                "single": {"aggregate": {"stddev_samp": {"priority": None}}},
                "empty": {"aggregate": {"var_pop": {"priority": None}}},
            })
            sql(db, """
                INSERT INTO task(id, project_id, title, visible, archived_at) VALUES
                    (4, 1, 'Hidden', false, NULL), (5, 1, 'Archived', true, now());
                CREATE FUNCTION hide_task() RETURNS trigger LANGUAGE plpgsql AS $$
                BEGIN
                    IF NEW.title = 'Hide' THEN NEW.visible := false; END IF;
                    RETURN NEW;
                END
                $$;
                CREATE TRIGGER hide_task BEFORE UPDATE ON task
                    FOR EACH ROW EXECUTE FUNCTION hide_task();
            """)
            verify_analyst(graphql)
            verify_member(graphql)
            closed = member_headers(2)
            result = graphql("{ task { id } }", closed)
            assert result == {"data": {"task": []}}, result
            result = graphql("""
                mutation {
                    update_task_by_pk(pk_columns: {id: "9223372036854775807"},
                                      _set: {title: "Closed project"}) { id }
                }
            """, closed)
            assert result == {"data": {"update_task_by_pk": None}}, result
            assert "project" not in task_fields(lambda query: graphql(query, member_headers(1)))
            for actor, total in (("9223372036854775807", 3), ("77", 1)):
                result = graphql(
                    "{ task_aggregate { aggregate { count } } }",
                    member_headers(1, role="analyst", actor=actor),
                )
                assert result == {"data": {"task_aggregate": {"aggregate": {"count": total}}}}, result
            verify_claim_lists(graphql)
            verify_shared_writes(graphql)
        assert sql(db, "SELECT id, name, is_open FROM project ORDER BY id") == "1|Published|t\n2|Other|f\n8|Read-only|t"
        assert sql(db, "SELECT id, title, priority FROM task ORDER BY id") == (
            "2|Verified|3\n4|Hidden|0\n5|Archived|0\n6|Accepted|0\n7|Also accepted|0\n9223372036854775807|Private|0"
        )
        assert sql(db, "SELECT id, source, created_by FROM task WHERE id IN (2, 6, 7) ORDER BY id") == (
            "2|manual|\n6|member|9223372036854775807\n7|member|9223372036854775807"
        )
        assert sql(db, "SELECT updated_by, update_source FROM task WHERE id = 2") == "77|member"
        assert sql(db, "SELECT count(*) FROM task WHERE id IN (6, 7) AND updated_by IS NULL") == "2"
        assert sql(db, "SELECT label FROM archive.task WHERE id = 1") == "Updated"
        assert sql(db, "SELECT budget FROM task WHERE id = 2") == (
            "12345678901234567890.000000000000000003"
        )
    print("Schema snapshot migration and GraphQL workflow passed.")


if __name__ == "__main__":
    main()
