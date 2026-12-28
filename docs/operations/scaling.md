# Poolers, replicas and rotated secrets

## Behind PgBouncer

pg-gql pools connections itself, so one server needs no pooler. Many servers may,
and transaction mode works. PgBouncer 1.22 is tested:

```ini
pool_mode = transaction
ignore_startup_parameters = statement_timeout
max_prepared_statements = 200
```

- Without the second line PgBouncer refuses the connection, and the server's log says
  `pooler-refuses-a-setting`. PgBouncer then drops the timeout instead of setting it:
  set `statement_timeout` on the role. `PG_GQL_REQUEST_TIMEOUT_MS` still ends a
  request that takes too long.
- Before 1.20 PgBouncer cannot pass on `standard_conforming_strings`, which the SQL
  pg-gql writes is only safe with. It is on unless a role or database turns it off;
  the server refuses a connection where it is.
- Without the third repeated reads and writes are not prepared, and cost PostgreSQL more. Each
  connection notices that by itself; answers are the same.
- Run migrations and `pg-gql` commands against PostgreSQL itself: they hold a lock
  for a session.

## Read replicas and rotated secrets

With `PG_GQL_REPLICA_HOST` (and `PG_GQL_REPLICA_PORT`), queries read a streaming
replica while it has everything written `PG_GQL_REPLICA_MAX_LAG_MS` (5000) ago;
otherwise, and for writes, the primary. Send `x-pg-gql-consistency: primary`
where a request must see the latest writes. `PG_GQL_REPLICA_POOL_SIZE` bounds
its connections apart from the primary's, and `pg_gql_replica_usable` and
`pg_gql_replica_reads_total` report its use.

`PG_GQL_DB_PASSFILE`, used instead of `PG_GQL_DB_PASSWORD`, is a libpq password
file read for each new connection, as is `PG_GQL_DB_SSLROOTCERT`, so both rotate
without a restart
([0026](../decisions/0026-queries-read-a-replica-that-keeps-up.md)).

To send some callers elsewhere, declare `routing` in the metadata. The first
rule that matches wins; anyone unmatched reads the replica, or the primary
without one:

```json
"routing": [{"role": "editor", "to": "primary"},
            {"session": {"x-hasura-region": "eu"}, "to": "eu"},
            {"headers": {"x-read-from": "reports"}, "to": "reports"},
            {"operation": "Report", "to": "reports"}]
```

A rule matches when everything it names does: the role, the session variables,
request headers (names in any case, values exactly) and the name of the
operation being run, which for a REST endpoint is its saved query's. Callers
choose their headers and operation names, so these only choose among standbys of
the one database, under the same permissions. A cached answer is kept per
destination.

A name such as `eu` is a further standby listed in
`PG_GQL_CONNECTIONS_PATH`:

```json
{"connections": {"eu": {"host": "db-eu", "port": 5432, "pool_size": 5,
                        "max_lag_ms": 5000}}}
```
