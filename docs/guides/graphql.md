# GraphQL over HTTP

`/v1/graphql` is the only GraphQL path. `POST` runs any operation; `GET` runs
queries. Answers are `Cache-Control: no-store`, and those of 1 KiB or more are
gzipped for clients that send `Accept-Encoding: gzip`. A request body must not
be compressed.

A body may hold 1 MiB (`PG_GQL_MAX_REQUEST_BYTES`), 65,535 values, as many as
PostgreSQL takes in one statement, and lists or objects 500 deep. Over that it is
refused with 413 before it is read. The documents in it may hold 64 KiB in all, so
send data as variables, and a bulk load in parts. A variable counts wherever it is
used: together an operation's arguments may hold 262,140 values. So may
`_entities`: its rows times the fields asked of each.

**Batches.** A `POST` body may be an array of up to 10 requests. They run in
order, each in its own transaction, under one request deadline, and the answer
is an array in the same order with HTTP 200. One entry's errors stay in its
place. A batch that is malformed or too long runs nothing. Once the answers
reach `PG_GQL_MAX_RESULT_BYTES`, later entries are not run and say so. If the
response is lost, any of the writes may have committed.

**Persisted documents.** Metadata may declare documents by their text:

```json
"persisted": ["query($id: Int!) { todo_by_pk(id: $id) { title } }"]
```

A client then sends `extensions.persistedQuery` with `version: 1` and the
SHA-256 of the exact text in place of `query`, by `POST` or `GET`. Declaring a
document grants nothing, and clients cannot add one: an unknown hash answers
`PersistedQueryNotFound`, and clients such as Apollo's then send the text,
which runs but is not kept. Sending both requires them to match. Documents are
part of the bundle digest. This is not an allowlist: other text still runs, unless
[`allowlist`](permissions.md#api-controls) is set.

## Requests and responses

`/v1/graphql` accepts GraphQL POST requests, alone or in
[batches](graphql.md). Queries
also accept GET with URL-encoded `query`, optional `operationName`, and
JSON-encoded `variables`. Mutations require POST. POST bodies require `Content-Type: application/json`
and UTF-8 encoding. Clients can request
`Accept: application/graphql-response+json` for structured GraphQL responses
with HTTP request-error statuses. The default is legacy `application/json`.
Set
`PG_GQL_ADMIN_SECRET` to protect the API routes. NDC routes require the
`x-hasura-admin-secret` header with an implicit or explicit admin role.
GraphQL also accepts scoped roles, by any way to [authenticate](authentication.md). An explicitly empty secret is a startup error. Keep the default
loopback listener when deploying behind a TLS terminator on the same host.

Each root field of a query is one statement, run after the one before it. What is nested in a
root is of one moment. Two roots may not be: a write between them shows in the second only.
All fields of a mutation are one transaction.

## Errors

An error has v2's `message`, and in `extensions` its `code` and the `path` to what is wrong,
by the names of fields and arguments:

```json
{"errors": [{"message": "field 'album_id' not found in type: 'album'",
             "extensions": {"path": "$.selectionSet.album.selectionSet.album_id", "code": "validation-failed"}}]}
```

| `code` | Why |
|---|---|
| `validation-failed`, `parse-failed`, `invalid-json` | The request does not fit the role's schema, or cannot be read |
| `constraint-violation` | A write broke a constraint, which the message names |
| `data-exception` | PostgreSQL could not take a value that the request gave |
| `permission-error` | The role's rule refuses the row to be written |
| `result-too-large`, `deadline-exceeded` | Ask for less at a time |
| `concurrent-update` | The write met another at the same rows and did nothing: send it again |
| `commit-unknown` | The connection was lost while the write was being kept: look before you send it again |
| `postgres-error`, `unexpected` | A fault of the database or the server, whose log names the answer's `x-request-id` |

The status is 200 for `application/json`, as in v2, and 4xx or 5xx for
`application/graphql-response+json`. What the HTTP request itself got wrong, such as its
media type or size, has its 4xx in both. An error never quotes a row the caller has not
sent ([0049](../decisions/0049-refusals-say-what-and-where.md)). For sign-in errors see
[authentication](authentication.md).

## Cached answers

A query may ask for its answer to be kept, as in v2:

```graphql
query @cached(ttl: 120) { todo { id title } }
```

The same document, variables, role, session variables and tenant are answered
from memory for up to `ttl` seconds (1 to 300, default 60).
`refresh: true` reads afresh. Writes do not invalidate it; a new revision drops
it. Queries that reach a remote schema, answers with errors and REST endpoints
are not cached.

**Shared between servers**, optionally: attach a Redis or Valkey, and what one server
has answered the others need not ask the database for.

```sh
PG_GQL_REDIS_URL=rediss://user:password@cache.example.com:6380/0  # redis:// without TLS
PG_GQL_REDIS_KEY=$(openssl rand -hex 32)                         # the same on every server
```

Which queries are cached, and for whom, does not change. Everything stored is
encrypted with `PG_GQL_REDIS_KEY`, and what was altered is ignored. Use another key for
each environment. If the Redis is slow or gone, servers go on without it: a request
waits at most `PG_GQL_REDIS_TIMEOUT_MS` (25) for a command. Set `maxmemory` and
`maxmemory-policy allkeys-lru` on it. Metrics: `pg_gql_shared_cache_up`, `_hits_total`,
`_misses_total`, `_failures_total` and `_rejected_total`, which should stay 0
([0039](../decisions/0039-a-shared-cache-is-optional.md)).

An authentication hook's answer is reused for the `max-age` of its
`Cache-Control`, at most an hour
([0025](../decisions/0025-cached-answers.md)). Metrics count
`pg_gql_cache_hits_total`, `pg_gql_cache_misses_total` and
`pg_gql_auth_cache_hits_total`.
