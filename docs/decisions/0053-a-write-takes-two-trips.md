# 0053: A write takes two trips to PostgreSQL

Status: accepted and implemented, 29 December 2026.

## Context

A write was four statements: `BEGIN`, the caller's session variables, the write itself and
`COMMIT`. Each was sent when the one before it had been answered, though nobody reads the
answers of the first two. A tenant's write had two more ([0030](0030-failover-and-idle-connections.md)).
With the database on another machine, waiting for them is most of what a write takes.

## Decisions

**A statement whose answer nobody reads travels with the next one.** `Connection.ahead`
hands it to libpq, which holds it back until the next statement is sent, and sends both at
once ("pipeline mode"). `BEGIN` goes this way, so a transaction begins with its first
statement.

| Trips | Before | Now | Hasura v2 |
|---|---:|---:|---:|
| A write | 4 | 2 | 5 |
| Each further root of the same mutation | 1 | 1 | 1 |
| A write of a tenant | 6 | 3 | – |
| A read | 1 | 1 | 1 |

A write that repeats is kept prepared. Preparing it takes one trip more the second time a
connection meets it, and two more when it is renewed, at most once a minute.

**`COMMIT` goes alone, when everything before it has been answered.** What decides whether
a write may stay is read from its answer: the role's rule on the rows written, the limits on
rows and size, the deadline. Sent along with the write, `COMMIT` would keep what the caller
is then told has failed.

**If one fails, those behind it are not run.** PostgreSQL skips them, and the statement
whose answer is read fails for the first one's reason.

**A connection that gave up on an answer sends nothing more.** That answer may still come.
libpq used to refuse the next statement by itself. It would now put it in line, take the late
answer for its own, and a `COMMIT` would keep a write reported as failed.

## Not chosen

- **No transaction around a write of one statement.** One trip, but it is kept before its
  answer is read, and the session variables would stay for the connection's next user.
- **`COMMIT` with the write where nothing is left to check.** One trip, but every lost
  connection would then answer `commit-unknown`. Now that is only one lost at the `COMMIT`.
- **All in one text,** `BEGIN; …; COMMIT`. PostgreSQL takes no parameters there, so values
  would have to be written into the SQL.
- **The session variables inside the write's own statement.** PostgreSQL does not promise to
  set them before the triggers and rules that read them.

## Limits

- libpq must be 14 or later, of 2021. CI runs the integration tests and eleven suites with 14,
  and everything else with the newest.
- `BEGIN` and the session variables have no line of their own in traces and metrics. Their
  time is in that of the statement they travel with.
- The roots of one query still take a trip each, as in v2.

## Tests

| What | Where |
|---|---|
| The trips of each kind of write, a tenant's too, and of a read. A write cut off at every step, on the way there and back, says truly whether it may have been made | `test/mutation/trips_e2e.py` |
| Statements sent together run in order, fail together and leave the connection usable. A late answer is never taken for another's | `test/integration/connection_test.zig` |
| Transactions and the pool under simulated faults | `test/sim/pool_transaction.zig` |
| Behind PgBouncer, which gives each transaction another connection | `test/operations/pooler_e2e.py` |
