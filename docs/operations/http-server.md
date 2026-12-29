# The HTTP server and its limits

## Listeners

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

With `PG_GQL_MANAGEMENT_PORT=8081`, `/query` takes an NDC-style request as an administrator:

```sh
curl -X POST http://127.0.0.1:8081/query -H 'Content-Type: application/json' -d '{
  "collection": "album",
  "query": {"fields": {"title": {"type": "column", "column": "title"}}, "limit": 5},
  "arguments": {}, "collection_relationships": {}
}'
```

This works as written in development mode. Otherwise add the `x-hasura-admin-secret` header.

## Connections and timeouts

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

A project's metadata may be 16 MiB, in its file or sent to `/revision`, and so may a catalog
snapshot.

## Limits on a request

Over one of these, a request fails. An answer is never cut short in silence.

| Limit | Default | Setting |
|---|---|---|
| Request body | 1 MiB | `PG_GQL_MAX_REQUEST_BYTES` |
| Values and nesting in a body | 65,535 values, 500 levels | |
| GraphQL text in a body | 64 KiB. Send data in variables | |
| Variable values, counted where they are used | 262,140 | |
| A document | 64 levels, 5,000 selections, 64 root fields | |
| Wait for a database connection | 5 s | `PG_GQL_POOL_WAIT_MS` |
| One statement | 30 s | `PG_GQL_DB_STATEMENT_TIMEOUT_MS` |
| Whole request, to the last database answer | 30 s | `PG_GQL_REQUEST_TIMEOUT_MS` |
| Rows read, nested ones included | 5,000 | `PG_GQL_MAX_ROWS` |
| Bytes read, enforced by PostgreSQL before sending | 5 MiB | `PG_GQL_MAX_RESULT_BYTES` |
| Rows written | 100,000 | `PG_GQL_MAX_WRITTEN_ROWS` |

- A read over its limit fails with the code `result-too-large`.
- A write that runs past its row or time limit is rolled back. A deadline during `COMMIT` is
  reported as an unknown outcome.
- A C connection has limits of 32 MiB and 100,000 rows and a 30 second statement timeout,
  without a deadline for the whole call.

To hold a role to less, see [API controls](../guides/permissions.md#api-controls).
