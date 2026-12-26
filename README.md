# pg-gql

[![CI](https://github.com/vsundar17697/zig-graphql/actions/workflows/ci.yml/badge.svg)](https://github.com/vsundar17697/zig-graphql/actions/workflows/ci.yml)

A PostgreSQL-backed GraphQL engine written in Zig, with a standalone HTTP
server, [reusable Zig modules](docs/modules.md), an experimental C ABI and a React console.
The working implementation supports schema snapshots, role-aware GraphQL
queries and mutations, and a separate NDC-style HTTP surface. PostgreSQL
access uses libpq ([ADR 0016](docs/decisions/0016-adopt-libpq.md)).

**Not released yet.** The server starts only with authentication configured, or
in development mode on loopback. [Running in production](docs/applications.md#running-in-production)
has the image, a Kubernetes manifest and what to settle first.
[Security policy](SECURITY.md) · [Changelog](CHANGELOG.md).
Open the [project dashboard](view.html) for status and the [app foundation](docs/production/foundation.md) for the ownership model.
See the [production plan](docs/production/README.md) for the Hasura v2
capability target, current limitations and validation results.

[Agent mission](MISSION.md) · [Execution handoff](docs/production/handoff.md) · [What this build serves and lacks](docs/standard.md)

## What to use it for

It fits when your data is in **one PostgreSQL database** and people or programs
should read and change it through an API, each seeing only what they may.

| Use | What does it | Held by |
|---|---|---|
| **The backend of a web or mobile app**: lists, details, search, forms, likes, comments | Queries and writes made from your tables, with [rules for each role](docs/applications.md#tables-views-and-enums) | [`photos_test.py`](test/app/photos_test.py), a small Instagram in a browser; [`photos.py`](test/perf/photos.py) times it |
| **Software sold to many customers** | [Tenants that share tables](docs/applications.md#tenants-that-share-tables), or [a database or schema each](docs/applications.md#isolation) | [`shared_rows_e2e.py`](test/cli/shared_rows_e2e.py), [`tenant_isolation_e2e.py`](test/cli/tenant_isolation_e2e.py), [`uses.py`](test/perf/uses.py) |
| **Moving off Hasura v2** on PostgreSQL, with its metadata and clients | [The importer](docs/importing.md), which names what it cannot convert | [`uwflow_app.py`](test/corpus/uwflow_app.py), a whole application on both; [`query_compare.py`](test/query/query_compare.py) and others |
| **Lists that stay current**: comments, orders, a dashboard's numbers, within about a second | [Subscriptions](docs/applications.md#subscriptions) and [streams](docs/applications.md#streams) | [`subscriptions_e2e.py`](test/http/subscriptions_e2e.py), [`streams_e2e.py`](test/http/streams_e2e.py) |
| **What is near, and what is in this area** | [PostGIS](docs/applications.md#location), with nothing to set up: nearest first page by page, within a distance, small outlines, the box for a map | [`extensions_e2e.py`](test/types/extensions_e2e.py), [`places.py`](test/perf/places.py) |
| **Search and "more like this"** by words, misspelt names or embeddings | [Text search, `pg_trgm` and pgvector](docs/applications.md#extensions), under the caller's own row rules | [`extensions_e2e.py`](test/types/extensions_e2e.py), [`uses.py`](test/perf/uses.py) |
| **Internal tools**, where each team sees different rows and columns | [Roles that combine](docs/applications.md#role-composition), allow lists and limits | [`permission_compare.py`](test/permission/permission_compare.py), [`controls_e2e.py`](test/permission/controls_e2e.py) |
| **One API over the database and services you have** | [Actions](docs/applications.md#actions), [remote schemas](docs/applications.md#remote-schemas), and [a subgraph](docs/applications.md#apollo-federation) for a gateway | [`action_compare.py`](test/mutation/action_compare.py), [`join_compare.py`](test/remote/join_compare.py), [`federation_compare.py`](test/federation/federation_compare.py) |
| **Telling other systems** that a row changed | [Database events](docs/applications.md#database-events), kept with the write and sent at least once | [`capture_e2e.py`](test/event/capture_e2e.py), [`delivery_e2e.py`](test/event/delivery_e2e.py) |
| **REST for partners** who do not want GraphQL | [Endpoints over stored operations](docs/applications.md#rest-endpoints-over-stored-operations), with OpenAPI | [`openapi_e2e.py`](test/cli/openapi_e2e.py), [`uses.py`](test/perf/uses.py) |
| **Many readers of the same answers** | [Cached answers](docs/applications.md#cached-answers), shared through a Redis if there is one; [read replicas](docs/applications.md#read-replicas-and-rotated-secrets) | [`shared_cache_e2e.py`](test/operations/shared_cache_e2e.py), [`replica_e2e.py`](test/operations/replica_e2e.py), [`uses.py`](test/perf/uses.py) |

### What not to use it for

| If you need | Because | Use |
|---|---|---|
| Something proven in production today, or a vendor to call | It is not released, and no application has run on it for real yet | Hasura v2, or PostGraphile |
| MySQL, SQL Server, MongoDB, or several databases in one graph | It serves one PostgreSQL database | Hasura, Data API builder or GraphJin |
| Analytics over millions of rows, or large exports | A read answers at most 5,000 rows and 5 MB, and runs on your live database | A warehouse; `COPY` for exports |
| Updates in milliseconds: shared editing, cursors, games | Subscriptions look once a second | Your own WebSocket service |
| An app that works offline | Nothing is kept on the device | A sync engine: PowerSync, Electric or Zero |
| A stream of events at high volume, or a queue | Events are rows in PostgreSQL | Kafka, NATS or a cloud queue |
| Work that takes many steps, waits or retries for days | An action is one call | Temporal, or your own service |
| Jobs on a schedule | Not built, by choice | `pg_cron`, or your platform's scheduler calling an endpoint |
| Sign-up, passwords and user accounts | It checks tokens and issues none | authentik, Keycloak, Auth0 or any OpenID provider |
| Files and images | Rows hold their addresses | Object storage |
| One graph over many teams' GraphQL services | It can be one of the services, not the gateway | Apollo Router or WunderGraph Cosmo |
| A back office for editors, with drafts and workflow | The console is for operators | Directus or another CMS |

**Not yet:** event triggers and asynchronous actions where tenants share tables.
[Everything it lacks](docs/standard.md#not-provided).

### Making it yours

Start at the top, and go down only when you must: each step is more code to keep.

| To | Do | You write |
|---|---|---|
| Say who sees and changes what | [Roles in the metadata](#scoped-graphql-roles) | JSON |
| Add a filter, a distance or a rank from a PostgreSQL extension | [Declare the extension](docs/applications.md#extensions) | JSON |
| Give an operation its own address | [An endpoint](docs/applications.md#rest-endpoints-over-stored-operations) | JSON, GraphQL |
| Add a value worked out from a row | [A computed field](docs/applications.md#computed-fields) | An SQL function |
| Answer what the generated queries cannot | [A function](docs/applications.md#functions) or [a native query](docs/applications.md#native-queries) | SQL |
| Check a write, or run your own code in it | [Input validation](docs/applications.md#input-validation) or [an action](docs/applications.md#actions) | An HTTP handler, in any language |
| Do something after a write | [An event trigger](docs/applications.md#database-events) | An HTTP handler |
| Put business rules in the same process and transaction | [A command](docs/applications.md#commands), as in [`examples/reservations`](examples/reservations) | Zig |
| Use one part without the server | [The modules](docs/modules.md), or [the C interface](docs/embedding.md) (experimental) | Zig, or anything that calls C |

**How this list is kept.** A use is recommended only while a test holds it, and each
that is about speed has a load in the performance check. CI fails if a test named
here is gone or no longer runs for each change, or a link leads nowhere
([`check.py`](docs/decisions/check.py), [why](docs/decisions/0040-a-recommended-use-has-a-test.md)). A change to
what the engine does changes this list in the same pull request. What is tested, and
what is not: [testing](docs/testing.md).

## Target architecture

**CRUD first. Workflows on the [horizon](docs/production/horizon.md).** Model business transitions in the app and generate functional coverage from their definitions.

| Layer | Owns |
|---|---|
| [Application](docs/production/foundation.md) | Editable Zig features, business rules, tests and deployment |
| [API contracts](docs/production/api.md) | REST and GraphQL bindings, one public naming convention, global IDs and cursor pages |
| [Tenant routing](docs/production/tenancy.md) | Verified claim → authorized tenant → database, schema or row scope. Same client operation across tenants |
| [Engine](docs/production/architecture.md) | Shared grants, planning, limits, transactions and telemetry |
| PostgreSQL | Qualified SQL, libpq adapter and database constraints |

Choose one isolation model at setup. It permanently defines migration scope. CLI and console manage one revision. [One mandatory standard](docs/production/standards.md) applies to every project. Migrate existing clients once. No Relay or legacy runtime mode. Streaming data, analytics and OLAP queries belong to independent systems. Scheduling, user directories and managed hosting remain outside the engine.

## Try the current server

```sh
docker compose up -d --wait
zig build
python3 test/bind.py pggql   # once: a server serves only a set-up database
PG_GQL_DEV_MODE=true PG_GQL_MANAGEMENT_PORT=8081 ./zig-out/bin/pg-gql-server &
curl -X POST http://127.0.0.1:8080/v1/graphql -H 'Content-Type: application/json' \
  -d '{"query": "{ album(limit: 5) { title } }"}'
curl http://127.0.0.1:8081/schema
curl -X POST http://127.0.0.1:8081/query -H 'Content-Type: application/json' -d '{
  "collection": "album",
  "query": {"fields": {"title": {"type": "column", "column": "title"}}, "limit": 5},
  "arguments": {}, "collection_relationships": {}
}'
```

A real project runs `pg-gql setup` with its own declaration instead; see
[Isolation](docs/applications.md#isolation).

`pg-gql-server --help` lists every setting with its default.

The server fails closed. It starts only with `PG_GQL_ADMIN_SECRET`, or with
`PG_GQL_DEV_MODE=true` on a loopback listener. It listens on `127.0.0.1`
unless `PG_GQL_LISTEN_HOST` says otherwise. The public listener serves
GraphQL, `/healthz` and `/readyz`. `/schema`, `/capabilities`, `/query`,
`/mutation` and `/metrics` exist only on the management listener
(`PG_GQL_MANAGEMENT_PORT`, default host `127.0.0.1`). `/metrics` needs no
secret on a loopback management listener. A non-loopback one requires the
admin secret. Browser requests are refused unless their origin is listed in
`PG_GQL_CORS_ORIGINS` (exact comma-separated origins, no wildcard). Dev mode
also accepts loopback origins. A database that is not on this machine
requires `PG_GQL_DB_SSLMODE=verify-full` with `PG_GQL_DB_SSLROOTCERT`.

## Requirements

- Zig 0.17.1 (pinned in `.zig-version` and CI)
- libpq (`brew install libpq` on macOS, `libpq-dev` on Debian/Ubuntu). Homebrew's keg-only
  install is found automatically; elsewhere, point the build at it with
  `zig build -Dlibpq-prefix=/path/to/libpq`.
- Docker (for Postgres-backed integration tests only — not needed for `zig build test`)

## Building and testing

```sh
zig version            # should match .zig-version (0.17.1)
zig build              # builds the library, the C ABI shared library, and pg-gql-server
zig build test         # fast unit tests, pure logic only, no Docker/network required
zig build test -Doptimize=safe  # optimized tests with safety checks
zig build sim -Dsim-seed=7  # replay one simulated pool/transaction run
zig build test --fuzz=200K -Dfuzz  # bounded LLVM fuzz run
docker compose up -d --wait
zig build test-integration   # Postgres-backed integration tests
```

`zig build test-integration` connects to the Postgres started by `docker-compose.yml`
(`postgres://pggql:pggql@localhost:15432/pggql`).

## Selecting tables for startup discovery

Set `PG_GQL_TRACKED_TABLES` to a comma-separated list of exact table or view
names in `public`. For example, `PG_GQL_TRACKED_TABLES=course,course_alias,review`
publishes those collections and derives foreign-key relationships between
them. Omitting the setting discovers all supported table and view relations
in `public`. Every selected column must have a supported type. Startup logs
the qualified column and PostgreSQL type for unsupported columns.

This setting selects collections at startup. All columns of each selected
collection participate in schema discovery. The application still needs
authentication and role-based access before serving application users.

### Metadata file

Use `PG_GQL_METADATA_FILE` to select tables and declare named relationships
from a version-controlled JSON file. Set this in place of
`PG_GQL_TRACKED_TABLES`.

```json
{
  "version": 1,
  "tables": ["album", "artist"],
  "relationships": [
    {
      "source": "artist",
      "name": "recordings",
      "target": "album",
      "kind": "array",
      "columns": [{"source": "artist_id", "target": "artist_id"}]
    }
  ]
}
```

Metadata tracks tables and views. A declared relationship can be
`object` or `array` and can join on multiple column pairs. It adds a field
alongside relationships inferred from foreign keys. Use `object` when the
target columns identify at most one row. Startup validates the metadata
against the available catalog before serving requests. Restart to apply a new
file.

The tracking list accepts bare public table names and qualified
`schema.table` names. For example, `["task", "archive.task"]` exposes
`task` and `archive_task`. To override the exposed name, add
`"collection_names": {"archive.task": "archived_tasks"}` to the metadata.
Use the exposed names in relationship and role declarations. The server rejects exposed-name collisions and derives
foreign-key relationships between tracked tables across schemas. Without a
tracking list, live discovery is limited to `public`.

### Export and serve a schema snapshot

After applying database migrations, set `PG_GQL_EXPORT_SCHEMA_FILE` to an
output path and run `pg-gql-server` with the database and tracking settings
for the deployment. It validates the metadata, atomically writes the schema
snapshot, and exits. The snapshot contains catalog rows for the tracked
tables. Keep the metadata file alongside it for relationship and role
configuration.

To serve from the snapshot, set `PG_GQL_SCHEMA_FILE` to its path and start
the server with the corresponding metadata. Database connections are opened
when requests need them. Set `PG_GQL_DB_CONNECT_TIMEOUT_SECONDS` to
control the libpq connection timeout (default 10 seconds, minimum 2).
Set `PG_GQL_DB_SSLMODE=verify-full` and `PG_GQL_DB_SSLROOTCERT` to the CA
certificate path to verify the database hostname and certificate.
`PG_GQL_DB_STATEMENT_TIMEOUT_MS` sets a PostgreSQL timeout per statement.
Re-export after schema changes and restart with
the new snapshot. Local development can omit both settings to discover the
catalog at startup.

With the integration database running and `psql` on your PATH, run
`zig build && python3 test/integration/snapshot_e2e.py` to verify the
workflow in a disposable database. The test user needs permission to create
databases.

The Linux integration job also runs the pinned `graphql-http` audit against
the authenticated snapshot-backed server. To include it locally, install
`graphql-http@1.22.4` and `graphql@16.15.0` in a temporary npm prefix and set
`PGGQL_TEST_HTTP_AUDIT_PREFIX` to that prefix before running the workflow.
Audit errors fail the run. Recommendations are reported separately.

### Admin HTTP access

`/v1/graphql` accepts GraphQL POST requests, alone or in
[batches](docs/applications.md#graphql-over-http). Queries
also accept GET with URL-encoded `query`, optional `operationName`, and
JSON-encoded `variables`. Mutations require POST. POST bodies require `Content-Type: application/json`
and UTF-8 encoding. Clients can request
`Accept: application/graphql-response+json` for structured GraphQL responses
with HTTP request-error statuses. The default is legacy `application/json`.
Set
`PG_GQL_ADMIN_SECRET` to protect the API routes. NDC routes require the
`x-hasura-admin-secret` header with an implicit or explicit admin role.
GraphQL also accepts configured scoped roles through the authentication
options below. An explicitly empty secret is a startup error. Keep the default
loopback listener when deploying behind a TLS terminator on the same host.

The HTTP server uses a fixed worker pool, `PG_GQL_HTTP_WORKERS` (default 16).
A worker is given a connection only once a request has arrived on it, so idle
keep-alive clients and slow senders do not hold one. Besides those being served
it holds `PG_GQL_HTTP_QUEUE_CAPACITY` more (default 512), fewer where the open
file limit (`ulimit -n`) is lower, and closes connections beyond that. An idle
connection is closed after `PG_GQL_HTTP_IDLE_TIMEOUT_SECONDS` (default 10).
`PG_GQL_HTTP_READ_TIMEOUT_SECONDS` (default 10) then bounds the time to read
the request headers and body together. The server closes incomplete headers
on timeout and sends HTTP 408 when a recognized request body stalls. A body
over 16 KiB, or one sent after `Expect: 100-continue`, is read by a worker.
HTTP keep-alive reuses connections for up to
`PG_GQL_HTTP_MAX_REQUESTS_PER_CONNECTION` requests (default 32). Early
responses close connections with unread request bodies. A client that pools
connections should retire idle ones sooner than the server does, so that no
request is sent on a connection the server is closing.

A malformed request head is answered 400, or 431 when too large, and the
connection closes. That includes heads another parser could frame differently,
such as `Content-Length : 5` or a repeated length, so that a proxy and the
server cannot disagree on where a request ends. `/metrics` counts them as
`pg_gql_http_malformed_requests_total`.

`PG_GQL_HTTP_WRITE_TIMEOUT_SECONDS` (default 10) bounds socket writes
once the server starts sending a response. An expired response write
closes the connection so its worker can serve another request.

Deployment probes can use `GET /healthz` for HTTP liveness and
`GET /readyz` for PostgreSQL readiness. Readiness returns HTTP 503 when no
pool slot is available or PostgreSQL cannot be reached. Both probes return
status only and are accessible without credentials.

On the management listener, `GET /metrics` exposes Prometheus text
metrics for HTTP connections, queue rejection, active workers, requests, and
read and write timeouts. Pool gauges report capacity, idle and reserved slots,
and waiting requests. Reserved slots include connections being established or
validated. Loopback scrapes need no credential. A non-loopback management
listener requires `x-hasura-admin-secret`.

Embedded callers bind a role the same way. Zig uses `pg_gql.engine`
(`compileProject`, then `planDocument` with `executor.run` or
`planMutationDocument` with `executor.runMutation`). C uses
`pg_gql_load_project`, `pg_gql_query_graphql_as` and
`pg_gql_mutate_graphql_as`. `pg_gql_query_graphql` and
direct executor calls are trusted operator access with no policy.
Ownership, threading and shutdown rules are in [docs/embedding.md](docs/embedding.md).
Applications with their own commands: [docs/applications.md](docs/applications.md).

Requests are bounded. A body may hold `PG_GQL_MAX_REQUEST_BYTES` (default 1 MiB),
65,535 values and 500 levels, and its documents 64 KiB in all: data goes in
variables, which may come to 262,140 values where they are used. Documents may nest 64 levels, expand to 5,000
selections and name 64 root fields. A request waits `PG_GQL_POOL_WAIT_MS`
(default 5,000) for a connection, each statement runs at most
`PG_GQL_DB_STATEMENT_TIMEOUT_MS` (default 30,000). One request may
read `PG_GQL_MAX_RESULT_BYTES` (default 5 MiB), which PostgreSQL enforces before
sending, and `PG_GQL_MAX_ROWS` rows, nested ones included (default 5,000), and
write `PG_GQL_MAX_WRITTEN_ROWS` (default 100,000). A read
over its limit is an error with the code `result-too-large`, never a part of the
answer. A request has `PG_GQL_REQUEST_TIMEOUT_MS` (default 30,000) from arrival to
the last database answer. A write that runs past either is rolled back. A
deadline during COMMIT is reported as an unknown outcome. A C connection has
limits of 32 MiB and 100,000 rows, and a 30 second statement timeout, without a
whole-call deadline.

Every response carries `x-request-id`, taken from a valid `traceparent`
header or generated. Log lines for failures carry the same id and the
PostgreSQL SQLSTATE. They never include database messages, row values,
headers or connection settings.

### PostgreSQL bigint and numeric

PostgreSQL `bigint` columns use the GraphQL `bigint` scalar. GraphQL
inputs accept a signed 64-bit integer or its decimal string. Responses
carry JSON integer tokens. Clients such as JavaScript that use
IEEE-754 doubles for JSON numbers need a lossless JSON decoder to preserve
values outside their safe integer range. Update existing variable
declarations for these columns from `Int` to `bigint`.

PostgreSQL `numeric` columns use the GraphQL `numeric` scalar. Send
fractional inputs as decimal strings to preserve precision. Integer inputs
are also accepted. Reads, mutation returning fields, and per-column
aggregates return decimal strings or null. Change existing `Float` variable
declarations for these columns to `numeric`. Integer averages and `bigint`
sums also return `numeric`. A sum of `smallint` or `integer` values returns
`bigint`. Each aggregate exposes only the column types it supports. Numeric columns
also support `stddev`, `stddev_pop`, `stddev_samp`, `variance`, `var_pop`,
and `var_samp`. PostgreSQL evaluates these functions, including their
empty-set and sample-size rules.

### GraphQL insert arguments

Use `insert_<table>(objects: …)` for one row or a list of rows and select
`affected_rows` or `returning` from the mutation response. If a client used
the legacy `object` argument, rename it to `objects` and move any selected
row fields under `returning`. Existing NDC procedure calls can still pass
`object`.

Use `insert_<table>_one(object: …)` for a single row returned directly.
It uses the same insert permissions, presets, and conflict handling as
the bulk mutation. An ignored conflict returns `null`.

### Scoped GraphQL roles

A metadata file can define read roles with per-collection column grants, an
optional row limit, and an ownership comparison against a session header.

```json
{
  "version": 1,
  "tables": ["todos"],
  "roles": [{
    "name": "user",
    "select": [{
      "collection": "todos",
      "columns": ["id", "title", "is_completed"],
      "owner": {"column": "user_id", "claim": "x-hasura-user-id"},
      "limit": 100
    }]
  }]
}
```

Roles require `PG_GQL_ADMIN_SECRET`. Test a scoped request with the admin
secret, `x-hasura-role: user`, and the declared session header. Introspection
uses the role's published schema. Scoped requests support GraphQL reads and explicitly granted writes.
Aggregates require `allow_aggregates: true` on the grant. The admin credential
is for operators and trusted backends.

For end-user reads, configure `PG_GQL_JWT_HS256_KEY` (at least 32 bytes),
`PG_GQL_JWT_ISSUER`, and `PG_GQL_JWT_AUDIENCE` together. Keep the admin
secret configured for operator access. Clients send `Authorization: Bearer
<token>` to either GraphQL endpoint. The token must include an expiration,
matching issuer and audience, and Hasura's
`https://hasura.io/jwt/claims` object with a default role, allowed roles,
and any session claims required by the policy. Clients can request a configured non-admin role
from their signed allowed-role list. Ownership claims are read from the
token. Bearer credentials apply to scoped GraphQL operations.

To allow public GraphQL access, set `PG_GQL_UNAUTHORIZED_ROLE` to a
configured role that needs no session claims. Requests without credentials
use that role's schema and permissions. An explicit invalid credential or
role header is rejected. The admin secret is still required for NDC routes
and administrative access.

Add `"insert_columns": ["title", "is_public"]` to an ownership-scoped
grant to enable inserts. The engine supplies the owner from the verified
session and checks the resulting rows before committing. Add
`"update_columns": ["title", "is_completed"]` and `"allow_delete": true`
to enable filtered updates and deletes. An empty client filter still applies
the ownership condition. Updates also check the resulting rows before commit.
A grant with both insert and update columns also permits upserts. The
existing owner must match the verified session before a conflict update.
Set `allow_explicit_owner` to true for clients that supply the owner in
the insert input. The supplied owner must match the verified claim.
Primary-key updates and deletes are available when the role can select every
key column. The engine applies the ownership condition alongside the key
and returns null when no accessible row matches.

An optional `row_filter` object adds fixed conditions to a grant. For
example, `"row_filter": {"visible": true, "archived_at": null}` requires a
visible row with no archive timestamp. Entries are ANDed with the owner and
client filters, and may refer to hidden columns. Non-null values support
text, UUID, Boolean, and integer columns. For write grants, the filter also
applies to target rows and the transactional insert or update check.

For Boolean conditions, add a `predicate` using `_and`, `_or`, and
`_not`. Column comparisons support `_eq`, `_neq`, `_lt`, `_lte`, `_gt`,
`_gte`, `_in`, `_nin`, and `_is_null`. Membership operators accept arrays
of typed literals and session references. A membership operand can also
reference a whole claim, for example
`{"project_id": {"_in": {"session": "x-hasura-project-ids"}}}`.
JWT claims can supply a JSON array directly or as a JSON-encoded string.
Trusted session headers use JSON-encoded strings. Every element must match
the column type. For example, this condition permits rows marked
public or assigned to the verified session user:

```json
{
  "predicate": {
    "_or": [
      {"is_public": {"_eq": true}},
      {"assignee_id": {"_eq": {"session": "x-hasura-user-id"}}}
    ]
  }
}
```

The predicate adds to ownership and fixed filters and applies to both
write targets and resulting rows. Every referenced session claim must be
present and valid.

A predicate can follow a configured or foreign-key-derived relationship.
For example, `"predicate": {"project": {"is_open": {"_eq": true}}}`
requires a related open project. A relationship predicate matches when any
related row satisfies the listed conditions. The metadata author can use
related collections and columns that the role cannot select directly.
The relationship uses the server's catalog mapping.

Use `insert_presets` to assign metadata-defined values to every row in an
insert. For example, `"insert_presets": {"source": "member"}` sets the
source on each insert by the role. Preset columns must be separate from
the role's `insert_columns` and ownership column. Presets use the same
supported literal types as `row_filter`.

Use `"insert_session_presets": {"created_by": "x-hasura-user-id"}` to set
a column from a verified session claim. For bearer requests, the engine
reads the claim from the signed token. A missing or invalid claim rejects
the insert. Session presets support text, UUID, Boolean, and integer columns.

The corresponding `update_presets` and `update_session_presets` apply to
primary-key and filtered updates and to the conflict-update branch of an
upsert. Preset columns must be separate from `update_columns`. An upsert
using an empty `update_columns` list still ignores conflicts.

Use `insert_check` and `update_check` objects for conditions that apply only
to the resulting row. They use the same syntax as `row_filter` and add to
the ownership and fixed row conditions. An upsert with conflict updates
requires both checks for returned rows. A failed check rolls back the
GraphQL mutation transaction.

An ownership column is optional for shared records. Configure a
`row_filter` or `predicate` to authorize updates and deletes without an
owner. An insert-only grant can also use an `insert_check` to scope new
rows. An explicit empty predicate grants access to every row allowed by the
remaining conditions.

To expose nested reads for a role, add a `relationships` list to the source
collection grant and a select grant for each target collection. The engine
uses the server's relationship mapping and applies the target's policy on
every nested read. A filtered object relationship can return `null`. The
generated GraphQL filter inputs include granted relationships. Reads, filtered
writes, and conflict updates apply the related table’s row policy when
evaluating relationship filters.

## Licence

[Apache License 2.0](LICENSE).
