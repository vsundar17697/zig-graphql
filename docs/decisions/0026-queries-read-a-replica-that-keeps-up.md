# 0026: Queries read a replica that keeps up

Status: accepted and implemented for G6.04.

## Context

B5 asks for read replicas, dynamic secrets and separate pool budgets, with
writes and consistency-sensitive reads on the primary.

## Decisions

**A replica shares the primary's database and credentials:** `PG_GQL_REPLICA_HOST`,
with its own pool (`PG_GQL_REPLICA_POOL_SIZE`).

**Only queries read it**, over GraphQL and REST endpoints. Mutations, typed
commands, events, actions, request counts and everything the operator does stay
on the primary, as does a request with `x-pg-gql-consistency: primary`.

**It is read while it keeps up.** Every 250 ms the server notes the primary's
position and asks the replica whether it is a standby that has replayed the
position noted `PG_GQL_REPLICA_MAX_LAG_MS` (5000) ago. Anything else, silence
and a promoted standby included, sends queries to the primary. A replica of a
database set up otherwise is refused like any connection.

**Secrets are read for each new connection:** `PG_GQL_DB_PASSFILE` is libpq's
password file, and `PG_GQL_DB_SSLROOTCERT` was already a file. Open connections
keep what they authenticated with.

**Connection templates are declared, not templated.** `routing` in the metadata
sends a caller's queries to `primary`, `replica` or a named connection, by role,
session variables, request headers and operation name; the first match wins.
Headers and names are the caller's choice, which is safe because every
destination holds the same database under the same permissions. Named connections are further
standbys of the same database (`PG_GQL_CONNECTIONS_PATH`), each with its own
pool and lag bound. A route that names a connection the server lacks, or a role
the metadata lacks, is refused.

**A read can be asked again.** A connection the server has closed is dropped
before use, and a data read whose standby goes away mid-query is run on the
primary.

## Limits

A query within the bound may not see a write just made. Writes are never routed,
nor is a connection to another database. Page, node and entity reads that lose a
standby mid-query are not asked again. A statement the standby
cancels for a recovery conflict fails; it is not retried on the primary. While
the primary is unreachable longer than the bound, the replica is not read.
