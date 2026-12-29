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

**A tenant's writes ask the database first.** Under tenancy each write
transaction takes a shared advisory lock and then checks that the database
places its tenant there at its epoch ([0023](0023-effects-keep-their-tenant.md)
did this for events only). `pg-gql setup` takes the lock exclusively while it
records placements, so it waits for writes under way and no write at an earlier
placement commits after it returns. It costs one trip more for each write
([0053](0053-a-write-takes-two-trips.md)).

## Limits

The timeline check is not fencing: a process started after the failover has seen nothing, and
a connection already open to the old primary stays until it drops. The
infrastructure must still stop the old primary. Losing no acknowledged write
needs synchronous replication; with asynchronous replication a promotion can
lose commits and their receipts together, and a retry then runs again.

The placement check covers writes through the server, not reads, and not the C
ABI, which has no epoch. An action handler or remote mutation is checked before
the call, so a move during the call does not recall it.
