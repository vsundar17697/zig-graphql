# Settings

The server is configured by environment variables alone. A `PG_GQL_*` name it does not
know stops it at startup. This page lists what `pg-gql-server --help` prints; CI checks
that no setting is missing.

An em dash means there is no default.

## Authentication

[How it works](../guides/authentication.md).

| Setting | Default | What it does |
|---|---|---|
| `PG_GQL_ADMIN_SECRET` | — | Admin secret for API and management routes. This or ADMIN_SECRETS is required unless DEV_MODE |
| `PG_GQL_ADMIN_SECRETS` | — | Up to four comma-separated admin secrets, all accepted, for rotation |
| `PG_GQL_UNAUTHORIZED_ROLE` | — | Role served to callers that present no credentials; needs an admin secret |
| `PG_GQL_JWT_HS256_KEY` | — | HS256 signing key (>= 32 bytes), in place of a JWK set |
| `PG_GQL_JWT_ISSUER` | — | Required `iss` claim |
| `PG_GQL_JWT_AUDIENCE` | — | Required `aud` claim |
| `PG_GQL_JWT_AUDIENCE_CLAIM` | `aud` | Claim that names the audience, such as client_id or azp |
| `PG_GQL_JWT_JWKS_URL` | — | JWKS URL; with no key setting it is discovered from JWT_ISSUER |
| `PG_GQL_JWT_JWKS_FILE` | — | JWKS file, in place of JWT_JWKS_URL |
| `PG_GQL_JWT_JWKS_REFRESH_SECONDS` | `60` | JWKS refresh interval |
| `PG_GQL_JWT_CLAIMS` | — | Claims namespace or JSON claims map (v2 claims_namespace/claims_map) |
| `PG_GQL_JWT_HEADER` | `Authorization: Bearer` | JSON as v2 `header`: `{"type": "Cookie" or "CustomHeader", "name": ...}` |
| `PG_GQL_JWT_ALLOWED_SKEW_SECONDS` | `0` | Clock skew allowed on exp/nbf, at most 600 |
| `PG_GQL_JWT_PROVIDERS` | — | JSON list of issuers; replaces the single-issuer JWT_* settings |
| `PG_GQL_AUTH_HOOK` | — | Webhook URL that resolves a session from request headers |
| `PG_GQL_AUTH_HOOK_MODE` | `GET` | GET (forward headers) or POST (`{"headers": ...}`) |

## Listeners

[How it works](../operations/http-server.md#listeners).

| Setting | Default | What it does |
|---|---|---|
| `PG_GQL_LISTEN_HOST` | `127.0.0.1` | Public listener address |
| `PG_GQL_LISTEN_PORT` | `8080` | Public listener port |
| `PG_GQL_MANAGEMENT_HOST` | `127.0.0.1` | Management listener address |
| `PG_GQL_MANAGEMENT_PORT` | — | Management listener port (metrics, revisions, console API); unset: none |
| `PG_GQL_CORS_ORIGINS` | — | Exact comma-separated allowed origins; no wildcard |
| `PG_GQL_CONSOLE_DIR` | — | Directory of the built console, served by the management listener at /console/ |
| `PG_GQL_CONSOLE_ORIGIN` | — | Origin of a console served elsewhere, allowed on the loopback management listener |
| `PG_GQL_CLIENT_IP_HEADER` | — | Header carrying the caller's address from a trusted proxy (last hop wins) |
| `PG_GQL_DEV_MODE` | — | true: serve without an admin secret, on loopback only; never in production |

## HTTP server

[How it works](../operations/http-server.md).

| Setting | Default | What it does |
|---|---|---|
| `PG_GQL_HTTP_WORKERS` | `16` | Requests worked on at a time |
| `PG_GQL_HTTP_QUEUE_CAPACITY` | `512` | Connections held besides those being served |
| `PG_GQL_HTTP_IDLE_TIMEOUT_SECONDS` | `75` | Keep-alive idle time before a connection closes |
| `PG_GQL_HTTP_READ_TIMEOUT_SECONDS` | `10` | Time to read one request |
| `PG_GQL_HTTP_WRITE_TIMEOUT_SECONDS` | `10` | How long a client may take nothing of its answer |
| `PG_GQL_HTTP_MAX_REQUESTS_PER_CONNECTION` | `32` | Requests served on one keep-alive connection |
| `PG_GQL_REQUEST_TIMEOUT_MS` | `30000` | End-to-end budget per request |
| `PG_GQL_SUBSCRIPTION_INTERVAL_MS` | `1000` | How often a subscription's data is read again |
| `PG_GQL_MAX_ROWS` | `5000` | Rows one request may read, nested ones included |
| `PG_GQL_MAX_WRITTEN_ROWS` | `100000` | Rows one request may write |
| `PG_GQL_MAX_RESULT_BYTES` | `5242880` | Bytes one request may read |
| `PG_GQL_MAX_REQUEST_BYTES` | `1048576` | Bytes one request body may hold |

## PostgreSQL

[How it works](../operations/scaling.md).

| Setting | Default | What it does |
|---|---|---|
| `PG_GQL_DB_HOST` | `127.0.0.1` | Primary host |
| `PG_GQL_DB_PORT` | `15432` | Primary port (development fixture default: set it in production) |
| `PG_GQL_DB_USER` | `pggql` | User |
| `PG_GQL_DB_PASSWORD` | — | Password; prefer DB_PASSFILE |
| `PG_GQL_DB_PASSFILE` | — | libpq passfile path |
| `PG_GQL_DB_NAME` | `pggql` | Database |
| `PG_GQL_DB_SSLMODE` | — | libpq sslmode; remote hosts require verify-full |
| `PG_GQL_DB_SSLROOTCERT` | — | CA bundle for verify-full |
| `PG_GQL_DB_CONNECT_TIMEOUT_SECONDS` | `10` | Connect timeout |
| `PG_GQL_DB_STATEMENT_TIMEOUT_MS` | `30000` | statement_timeout per statement |
| `PG_GQL_DB_IDLE_SECONDS` | — | Close pooled connections idle this long; unset: kept until they age out |
| `PG_GQL_POOL_SIZE` | `5` | Primary pool size |
| `PG_GQL_POOL_WAIT_MS` | `5000` | Wait for a pooled connection before 503 |
| `PG_GQL_REPLICA_HOST` | — | Read replica host; unset: reads use the primary |
| `PG_GQL_REPLICA_PORT` | `DB_PORT` | Read replica port |
| `PG_GQL_REPLICA_POOL_SIZE` | `POOL_SIZE` | Read replica pool size |
| `PG_GQL_REPLICA_MAX_LAG_MS` | `5000` | Replica lag above which reads go to the primary |
| `PG_GQL_CONNECTIONS_PATH` | — | JSON file of further named read replicas |

## Schema and metadata

[How it works](../operations/metadata.md).

| Setting | Default | What it does |
|---|---|---|
| `PG_GQL_METADATA_FILE` | — | Metadata (project) file to serve |
| `PG_GQL_SCHEMA_FILE` | — | Serve from this catalog snapshot instead of introspecting |
| `PG_GQL_EXPORT_SCHEMA_FILE` | — | Write a catalog snapshot here and exit |
| `PG_GQL_EXPORT_ENUM_TABLES` | — | Comma-separated tables exported as enums (with EXPORT_SCHEMA_FILE) |
| `PG_GQL_EXPORT_FUNCTIONS` | — | Comma-separated functions exported (with EXPORT_SCHEMA_FILE) |
| `PG_GQL_TRACKED_TABLES` | — | Comma-separated public tables to serve when no METADATA_FILE |
| `PG_GQL_CONTRACT` | — | Expected contract digest; startup fails on mismatch |
| `PG_GQL_SYNC_SECONDS` | — | Follow revisions activated on other replicas, polling every 1-60; unset: off |
| `PG_GQL_TENANCY_PATH` | — | Tenancy manifest; requires JWT |
| `PG_GQL_CURSOR_KEYS` | — | Comma-separated cursor signing keys (>= 32 bytes; first signs) |
| `PG_GQL_CURSOR_TTL_SECONDS` | `86400` | Cursor lifetime |
| `PG_GQL_RECEIPT_TTL_SECONDS` | `86400` | Idempotency receipt lifetime |
| `PG_GQL_EVENT_CLEANUP_SECONDS` | `60` | How often events past their trigger's retention are removed |

## Shared cache

[How it works](../guides/graphql.md#cached-answers).

| Setting | Default | What it does |
|---|---|---|
| `PG_GQL_REDIS_URL` | — | redis:// or rediss:// (TLS) URL of a Redis or Valkey that servers share @cached answers through; unset: each keeps its own |
| `PG_GQL_REDIS_KEY` | — | Seals what is kept there (>= 32 bytes); the same on every server that shares, another for each environment |
| `PG_GQL_REDIS_CA_FILE` | — | CA bundle for rediss; unset: the system's |
| `PG_GQL_REDIS_TIMEOUT_MS` | `25` | The longest a request waits for it, at most 1000 |

## Telemetry

[How it works](../operations/telemetry.md).

| Setting | Default | What it does |
|---|---|---|
| `PG_GQL_OTLP_ENDPOINT` | — | OTLP/HTTP traces endpoint |
| `PG_GQL_OTLP_LOGS_ENDPOINT` | — | OTLP/HTTP logs endpoint |
| `PG_GQL_OTLP_METRICS_ENDPOINT` | — | OTLP/HTTP metrics endpoint |
| `PG_GQL_OTLP_METRICS_SECONDS` | `60` | Metrics export interval |
| `PG_GQL_OTLP_HEADERS` | — | JSON list of `{"name","value"}` sent to OTLP endpoints |
| `PG_GQL_TRACE_SAMPLE` | `1` | Trace sampling ratio 0-1 |
| `PG_GQL_TELEMETRY_QUEUE` | `1024` | Buffered telemetry events before dropping |

## Operators (management access)

[How it works](../operations/operators.md).

| Setting | Default | What it does |
|---|---|---|
| `PG_GQL_OPERATORS_PATH` | — | JSON file of service operators and their scopes |
| `PG_GQL_OPERATOR_JWT_ISSUER` | — | Operator SSO token issuer |
| `PG_GQL_OPERATOR_JWT_AUDIENCE` | — | Operator SSO token audience |
| `PG_GQL_OPERATOR_JWT_HS256_KEY` | — | Operator SSO HS256 key |
| `PG_GQL_OPERATOR_JWKS_URL` | — | Operator SSO JWKS URL; with no key setting it is discovered from the issuer |
| `PG_GQL_OPERATOR_NAME_CLAIM` | `sub` | Claim naming the operator |
| `PG_GQL_OPERATOR_GROUPS_CLAIM` | `groups` | Claim listing the operator's groups |
| `PG_GQL_OPERATOR_GROUP_SCOPES` | — | group=scope pairs, comma separated (readers=read,ops=deploy) |
