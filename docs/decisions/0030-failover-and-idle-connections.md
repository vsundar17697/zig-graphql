# 0030: An older timeline is refused, and idle connections are given back

Status: accepted and implemented for G6.10.

## Context

After a failover the old primary may answer again, still writable, to whatever
resolves to it. A process per tenant also holds its pool while the tenant is
quiet.

## Decisions

**A process keeps the highest WAL timeline a primary has shown it** and refuses
a new connection on an earlier one, or on a standby once it has seen a primary.

**`PG_GQL_DB_IDLE_SECONDS` closes connections idle that long.**

## Limits

This is not fencing: a process started after the failover has seen nothing, and
a connection already open to the old primary stays until it drops. The
infrastructure must still stop the old primary. Losing no acknowledged write
needs synchronous replication; with asynchronous replication a promotion can
lose commits and their receipts together, and a retry then runs again.
