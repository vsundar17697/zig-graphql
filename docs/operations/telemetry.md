# Telemetry

Every request has a trace id: the caller's `traceparent`, or a new one. The
response returns it as `x-request-id`, and each statement ends with
`/*trace_id='…'*/`, so PostgreSQL's logs and activity views name the request.
Not one that repeats: PostgreSQL keeps those prepared, under one text for all
who ask. The `sql` span below still has its time.

**Prepared statements.** A connection prepares a read or a write the second time it sees it, up to
64 of them, and again every minute, so that a changed column is not read by its old
type for longer (see [decision 0043](../decisions/0043-repeated-writes-are-prepared.md) before
changing a `timestamp` to a `timestamptz`). PostgreSQL picks between a plan for the values given and one for any value; if
it picks badly for tenants of very different sizes, set `plan_cache_mode` to
`force_custom_plan` on the server's role.

**Traces.** `PG_GQL_OTLP_ENDPOINT` is a collector's full traces URL (HTTPS, or
loopback HTTP), sent OTLP/HTTP JSON. A request is a server span, child of the
caller's, with `authenticate`, `plan` (reading, validating, permissions and SQL),
`pool_wait`, `sql` and `respond` under it. `sql` names the kind of statement,
never its text. A request keeps 16 stages and counts the rest in
`pg_gql.spans_dropped`. `PG_GQL_TRACE_SAMPLE` (1) is the share of requests that
went well whose traces are sent, chosen by trace id so replicas agree. Failed
requests, errors inside a 200 among them, are all sent.

**Metrics** are served at `/metrics` on the management listener only:
`PG_GQL_MANAGEMENT_PORT`, without a secret on loopback and with the admin secret
elsewhere. Latency, response and error counts by route class, database errors by
SQLSTATE class, statement and pool-wait latency, and pool and connection gauges.
Each event trigger has `pg_gql_events` by status and `pg_gql_event_lag_seconds`,
the wait of its oldest unsent event; `pg_gql_event_backlog_readable` is 0 when a
scrape could not read them. No label comes from a request.
[`deploy/monitoring`](../../deploy/monitoring) holds Prometheus alert rules and a
Grafana dashboard over these. The rules scrape job `pg-gql`; the event alerts
clear once the events are delivered or pruned (`POST /events/prune`).

**Audit.** Each write, each request answered with errors and each refusal
(401, 403, 429, 5xx) logs one `audit {…}` line: trace id, route, registered
operation, role, `x-hasura-user-id`, tenant, whether it wrote, status, error
count, SQLSTATE and duration. The serving thread writes it, so it is not dropped
like an event. It goes to standard error: collect and retain it there. It records
attempts; `errors` 0 with status 200 means the write committed.

**Events.** `server.Config.observer` receives the same data per request, without
role, user or tenant. `exportFn` runs on its own thread and must return within a
bounded time. A slow or failing exporter or collector never delays a request: the
buffer (`PG_GQL_TELEMETRY_QUEUE`, 1024) drops events, counted by
`pg_gql_telemetry_events_dropped_total` and
`pg_gql_telemetry_export_failures_total`.

**OTLP metrics and logs.** `PG_GQL_OTLP_METRICS_ENDPOINT` and
`PG_GQL_OTLP_LOGS_ENDPOINT` are full URLs, held to the same rule as traces.
Metrics are what `/metrics` answers, under the same names, as cumulative sums,
gauges and histograms every `PG_GQL_OTLP_METRICS_SECONDS` (60) and once on
stopping. Logs are the lines written to standard error, the audit record with
its role, user and tenant among them, sent each second; up to
`PG_GQL_TELEMETRY_QUEUE` wait, a longer line is cut at 2048 bytes, and what is
lost is counted as dropped. Standard error keeps every line, so collect that
where nothing may be lost. A failed send is counted, not logged.
`PG_GQL_OTLP_HEADERS`, a JSON list of `{"name", "value"}`, is sent with all
three. An application that starts the server exports its logs once it takes the
server's `std_options` ([custom applications](../guides/custom-applications.md)).

## What the metrics and logs hold

On the management listener, `GET /metrics` exposes Prometheus text
metrics for HTTP connections, queue rejection, active workers, requests, and
read and write timeouts. Pool gauges report capacity, idle and reserved slots,
and waiting requests. Reserved slots include connections being established or
validated. Loopback scrapes need no credential. A non-loopback management
listener requires the admin secret, or an [operator](operators.md) with the `metrics` scope.

Every response carries `x-request-id`, taken from a valid `traceparent`
header or generated. Log lines for failures carry the same id and the
PostgreSQL SQLSTATE. They never include database messages, row values,
headers or connection settings.
