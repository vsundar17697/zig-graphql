# 0036: Streams follow a cursor

Status: accepted and implemented, 23 December 2026. It adds v2's
`<table>_stream` subscriptions to [0034](0034-subscriptions-are-queries-read-again.md).

## Decisions

**A stream is a list query with three arguments filled in:** rows past the cursor,
in its order, up to the batch size. It is lowered to that query, so filters,
column permissions, row limits and tenants hold without a rule of their own. The
cursor's column is read under a name no document can use, and taken out of the
answer.

**A batch ends where the value changes.** The query reads `WITH TIES`, as v2's
does. Cutting a batch between two rows of one value would skip the second, since
the next read starts past that value.

**The cursor belongs to the read, not the client.** Subscribers with the same
operation, permissions and cursor share a read. One that was sent a batch moves
to the read of the next cursor and joins whoever is there. What each started from
sets nobody apart, so clients that began at different rows share one read once
they have caught up.

**A client that lags keeps its place.** An ordinary subscription skips to the
newest answer. A stream's subscriber that has not taken its last batch stays at
its cursor and reads from there later. It costs a read of its own meanwhile, and
the others go on.

**One batch an interval, also while catching up,** as in v2: the client sets its
pace with `batch_size`.

## Limits

- Rows appear in commit order, not key order, so a row committed after a later
  key was sent is missed. v2 has the same gap. Closing it takes the replication
  log or a wait for older transactions. Event triggers are there for work that
  must not be lost.
- One column to a cursor.
- A server that restarts forgets cursors; the client says where to go on.
