# 0022: Events are delivered at least once, under one ID

Status: accepted and implemented for G5.05.

## Context

0021 records events. v2 posts each to the trigger's webhook. Against v2.50.3:

- any 2xx delivers; every other answer, a redirect included, is retried as
  `retry_conf` says (by default not at all, 10 seconds apart, 60 seconds each);
- `Retry-After` on a failing answer sets the wait, and is followed past the
  declared retries without limit;
- redelivery keeps the event's ID and starts its retries over;
- a manual invocation is an event with `op` `MANUAL` and the payload as `new`.

## Decisions

**Any instance delivers, holding a lease.** An event is claimed with
`SKIP LOCKED` and a fresh token. Only the holder of the token changes its state,
so an answer arriving after the lease passed on is logged and nothing else. No
transaction or revision is held while the receiver works.

**At least once.** A lease that lapses means nobody knows whether the receiver
acted, so the event is sent again with the same `id`, which is also the
`Idempotency-Key`. Receivers must treat it as one event. A lapse is not a
retry; after five the event ends in `error`, so that one which stops its worker
does not do so for ever.

**Order is not promised.** Due events go oldest first, several at a time.

**A slow receiver takes only its share.** An instance has at most 64 calls in
flight, and 8 of one trigger.

**`Retry-After` is bounded** at 100 attempts and a day's wait.

**Operator routes, on the management listener:** `GET /events` (backlog counts
and recent events), `GET /events/<id>` (with attempts), `POST
/events/<id>/redeliver`, `POST /events/invoke`, `POST /events/prune`.

**No scheduled cleanup.** v2's `cleanup_config` runs on a schedule, and
scheduling is out of scope: call `prune` from a scheduler. It never removes an
event being sent, and removes pending ones only when asked for them.

**An instance serves its own tenant's events.** Claims and operator routes are
limited to the schemas the instance serves.

## Differences from v2

The calls, their bodies and how events end match. `trace_context` is always
null, `user-agent` is `pg-gql`, and `Idempotency-Key` is added. At most 4 KiB
of an answer is kept, and request headers are not logged.

## Not built

Response transforms for events, per-instance batch settings, and delivery
metrics.
