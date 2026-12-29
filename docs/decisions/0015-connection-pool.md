# 0015 — Connection pool: fixed-size, served in turn, lazy invalidation

## Status

Accepted. Written in milestone 5 for a pool that was there already; it predates
[0016](0016-adopt-libpq.md) (libpq) and survived it unchanged. Brought up to date
on 29 December 2026, when waiting in line was added.

## Context

The HTTP server answers requests on several threads, so database connections
need sharing without cross-talk: a connection mid-transaction cannot serve two
requests. Requirements: a bounded number of connections, safe reuse after
SQL-level errors (the ROLLBACK path of
[0011](0011-mutation-transactions.md) depends on it), and no correctness
dependence on health guesswork.

## Decision

A fixed-size pool (`pg_wire/pool.zig`) of heap-allocated `*Connection`
handles with four properties:

- **Blocking `acquire`**: an idle connection is handed out immediately; below
  `max`, a new one is dialed; at `max`, the caller waits, for up to
  `PG_GQL_POOL_WAIT_MS` (5 s). Then it is refused.
- **In turn**: those who wait stand in line. What comes free, a connection or the
  place of one that broke, is handed to the first of them. It used to go back
  among the idle ones for anyone to take, and a caller who had just come was often
  quicker than the one being woken for it. Under load some then waited their five
  seconds in vain while others were served at once.
- **Lazy invalidation instead of ping-per-checkout**: no health round-trip on
  acquire. The `Lease` carries a `broken` flag; `markBrokenUnless` marks the
  connection poisoned on any error *except* `error.ServerError` — a healthy
  connection correctly reporting a SQL-level failure, safe to reuse precisely
  because the driver resyncs after errors (originally the
  drain-to-ReadyForQuery fix in 0011; now libpq's own behavior). Anything
  else (transport failure, unknown state) closes the connection on release
  rather than risking a corrupted reuse. A per-checkout ping taxes every
  request to defend against a rare failure that lazy invalidation already
  converts into one failed request followed by a fresh dial. Only a connection
  idle for 30 s is asked first, and one older than 30 minutes is replaced.
- **Synchronization via `std.Io.Mutex`/`std.Io.Condition`**, taking the calling
  thread's own `Io` instance per call; the underlying futex state is shared
  across threads regardless of which `Io` issued a given call.

| Not chosen | Why |
|---|---|
| Let anyone take what comes free, and only wake the first | What it was. Quicker by the time it takes to wake a thread, and unfair without bound |
| Unfair until somebody has waited for a while, as Go's mutex | Two ways of working to reason about, to win back a cost that did not show |

## Consequences

- A connection killed mid-lease costs exactly one failed request; the pool
  replaces it on the next acquire (integration-tested).
- The first request after a database restart can fail once per pooled
  connection (lazy invalidation's known cost).
- Leases are manual (`markBrokenUnless` on error, then `release`; a second
  `release` does nothing).
- A connection stands unused while the thread it was handed to wakes up. It did
  not show: with 32 callers and five connections a lookup by key was answered
  14,506 times a second, against 14,577 before (medians of nine runs, laptop). The
  slowest 1 in 100 took 3.3 ms in place of 5.9, and 96 ms in place of 200 where
  each query waits 10 ms in PostgreSQL.

## Tests

| Claim | Test |
|---|---|
| Those who wait are served in the order they came, and nobody goes ahead | `src/pg_wire/pool.zig`, "callers are served in the order they came, and nobody goes ahead of them" |
| No turn is lost when a dial fails, a connection is dead, or a caller gives up | `src/pg_wire/pool.zig`, "no turn is lost when connections fail and callers give up" |
| One borrower for each connection, honest outcomes and recovery, for 300 seeds of faults | `test/sim/pool_transaction.zig` |
| One database behind PgBouncer | `test/operations/pooler_e2e.py` |
