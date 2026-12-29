# The HTTP server and its limits

## Listeners

The server fails closed. It starts only with `PG_GQL_ADMIN_SECRET`, or with
`PG_GQL_DEV_MODE=true` on a loopback listener. It listens on `127.0.0.1`
unless `PG_GQL_LISTEN_HOST` says otherwise. The public listener serves
GraphQL, `/healthz` and `/readyz`. `/metrics`, `/revision`, `/explain` and the rest of
administration exist only on the management listener
(`PG_GQL_MANAGEMENT_PORT`, default host `127.0.0.1`). `/metrics` needs no
secret on a loopback management listener. A non-loopback one requires the
admin secret. Browser requests are refused unless their origin is listed in
`PG_GQL_CORS_ORIGINS` (exact comma-separated origins, no wildcard). Dev mode
also accepts loopback origins. A database that is not on this machine
requires `PG_GQL_DB_SSLMODE=verify-full` with `PG_GQL_DB_SSLROOTCERT`.

## Connections and timeouts

The server works on `PG_GQL_HTTP_WORKERS` requests at a time (default 16). A
request takes one of these places once it has arrived, and gives it up for as
long as it waits for somebody outside: a service it called, or a client that is
still sending. What a client does not take of its answer at once is sent later,
without a place. So slow services and slow clients do not hold up the others.
Two things still can:

- Queries that wait for PostgreSQL keep their places. Where a migration locks a
  table for long, the requests that wait for it can take them all.
- So do requests that wait outside once these hold 80 MB together
  (`PG_GQL_HTTP_WORKERS` × `PG_GQL_MAX_RESULT_BYTES`).

`/healthz` and `/readyz` have threads of their own and are answered all the same.

| | Default | Setting |
|---|---|---|
| Connections held besides those being served | 512 | `PG_GQL_HTTP_QUEUE_CAPACITY` |
| An idle connection is closed after | 75 s | `PG_GQL_HTTP_IDLE_TIMEOUT_SECONDS` |
| Headers and body together must arrive within | 10 s | `PG_GQL_HTTP_READ_TIMEOUT_SECONDS` |
| A client may take nothing of its answer for | 10 s | `PG_GQL_HTTP_WRITE_TIMEOUT_SECONDS` |
| Requests on one connection | 32 | `PG_GQL_HTTP_MAX_REQUESTS_PER_CONNECTION` |

- When all connections are taken, the one that has been idle for longest makes
  room for a new one. A new one is refused only when none is idle.
- A connection may need two open files, its own and that of a service called for
  it. The server raises its limit to the highest it may (`ulimit -Hn`) and holds
  fewer connections, with a line in the log, where that is not enough.
- What keeps connections to the server, a proxy or a client, must give up idle
  ones before the server does. Otherwise a request can be sent on a connection
  that is just being closed, which a proxy answers with 502. Load balancers of
  [AWS](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/edit-load-balancer-attributes.html)
  and nginx wait 60 seconds. Those of
  [Google Cloud](https://docs.cloud.google.com/load-balancing/docs/https/request-distribution)
  wait 600: behind one, set `PG_GQL_HTTP_IDLE_TIMEOUT_SECONDS` to 620. More idle
  connections do no harm, since they make room.
- A client of HTTP/1.0 gets one answer on a connection, which then closes.
- Headers that do not arrive in time end the connection; a body that does not is
  answered 408. An answer sent before the body was read ends it too.
- Answers that clients have yet to take may be 80 MB together. Over that, the
  client that has taken nothing for longest is cut off.

[Decision 0054](../decisions/0054-who-waits-gives-up-its-place.md) has the
reasons, and what each kind of waiting costs in memory.

A malformed request head is answered 400, or 431 when too large, and the
connection closes. That includes heads another parser could frame differently,
such as `Content-Length : 5` or a repeated length, so that a proxy and the
server cannot disagree on where a request ends. `/metrics` counts them as
`pg_gql_http_malformed_requests_total`.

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
| Wait for a database connection, first come, first served | 5 s | `PG_GQL_POOL_WAIT_MS` |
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
