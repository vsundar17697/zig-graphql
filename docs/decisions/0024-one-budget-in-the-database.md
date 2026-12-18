# 0024: A role's request budget is a row of the database

Status: accepted and implemented for G6.01.

## Context

`requests_per_minute` was counted in each process, so two replicas allowed twice
the limit and a restart forgot the count. B3 asks for one budget and a declared
behaviour when it cannot be checked. Redis would be a second stateful service
with its own failure modes; every replica already shares the database.

## Decisions

**The count is a row** of `pggql_control.rate`, one for each role, and for each
tenant where there are tenants. One statement counts a request if the minute's
limit is not spent.

**The database's clock names the minute**, so replica clocks do not matter. A
row one minute ahead of a transaction is counted into; a row further ahead, a
clock that went back, starts again.

**A spent budget is remembered** by the replica that learns of it until the
minute ends, so refused requests cost no statement.

**An unreachable budget is declared:** `limits.outage` is `refuse`, the default,
answering 503 `rate-limit-unavailable`, or `admit`. A request waits a second to
be counted. Both count in `pg_gql_rate_limit_outages_total`.

**The server's role must be able to count**, or the server does not start:
`GRANT SELECT, INSERT, UPDATE ON pggql_control.rate`. Row security keeps a
tenant's role to its own schema's rows.

## Limits

The table is unlogged: a crash or a promoted standby starts the minute again.
A statement cut off while waiting may still count. Windows are fixed minutes, so
a burst across a boundary may take two budgets. Replicas of an older release
count their own until replaced.
