# 0045: A busy server is ready

Status: accepted and implemented, 26 December 2026.

## Context

`/readyz` took a spare database connection and asked it. With none to spare it
answered 503. Under steady load that was every probe, so Kubernetes would have
taken a healthy server away for being busy, and given its load to the others,
which would then have gone the same way.

## Decision

**With every connection in use, the last one given back speaks for the database.**
If one came back working within `acquire_timeout_ms` (five seconds, as long as a
caller waits for one), the server is ready. If none did, nobody is being served,
and it is not.

With a connection to spare nothing changes: it is asked. Nor for a server whose
metadata is behind, which is never ready.

## Not done

A connection kept for probes. It would show that the database can be reached, not
that anybody is served, and costs each server a connection.

## Tests

`test/operations/ready_e2e.py`: six callers on two connections, with 150 probes
that must all be answered 200 (none was before); then the database is paused, the
server must stop being ready within 15 seconds and stay so, and be ready again
when it resumes. A unit test in `src/pg_wire/pool.zig` holds how long proof lasts,
and that a failed connection is none.
