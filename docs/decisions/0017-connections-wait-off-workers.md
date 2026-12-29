# 0017 — Connections wait off the workers

## Status

Superseded by [0054](0054-who-waits-gives-up-its-place.md), which keeps the thread that
watches all connections. Accepted 2026-12-14.

## Context

Each HTTP worker served one connection for its whole keep-alive life. The
release rehearsal showed the cost: with 16 workers and 48 pooled clients,
p99 reached 10 s at 100 requests per second, and 200 half-sent requests reset
legitimate clients. Idle and slow peers decided how much work was done.

## Decision

One dispatcher thread polls every connection that is not being served and
gives it to a worker once a request has arrived: the head and declared body,
or the first 16 KiB. It keeps the idle and read deadlines, and a worker hands
a kept-alive connection back. Held connections are capped at workers plus
`PG_GQL_HTTP_QUEUE_CAPACITY`, and by the open file limit.

## Consequences

- A quiet client costs a descriptor, not a worker.
- A body over 16 KiB, or one behind `Expect: 100-continue`, is still read by a
  worker under the read deadline, so enough such slow uploads can occupy all
  workers.
- `poll` over the parked set is linear; a cap in the thousands would want
  `kqueue`/`epoll`.
- `PG_GQL_HTTP_QUEUE_CAPACITY` now counts held connections, and defaults to 512.
