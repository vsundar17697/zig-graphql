# 0026: Queries read a replica that keeps up

Status: accepted and implemented for G6.04.

## Context

B5 asks for read replicas, dynamic secrets and separate pool budgets, with
writes and consistency-sensitive reads on the primary.

## Decisions

**One replica, the primary's database and credentials:** `PG_GQL_REPLICA_HOST`,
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

**Connection templates are not built.** v2's choose a source by role and
request; here the client asks for the primary by header.

## Limits

A query within the bound may not see a write just made. A statement the standby
cancels for a recovery conflict fails; it is not retried on the primary. While
the primary is unreachable longer than the bound, the replica is not read.
