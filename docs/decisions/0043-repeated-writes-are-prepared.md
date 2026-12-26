# 0043: Writes that repeat are prepared

Status: accepted and implemented, 26 December 2026.

A like or a comment cost PostgreSQL more than under Hasura v2: 1.2 ms of CPU against 0.9 to
1.2. The statement ran for 0.2 ms and was planned for 0.6, each time. Reads that repeat have
been kept prepared since 23 December; writes were not, because a kept statement may stop
fitting the schema, and inside a transaction a failure cannot simply be asked again.

## Decisions

**Writes are kept as reads are:** from the second time a connection sees one, up to 64
statements for both, prepared again every minute.

**A failure that may be the kept statement's is asked again whole, unprepared.** The
transaction was undone, so nothing is written twice. These are SQLSTATE classes `0A`, `22`,
`26` and `42`. A constraint, a refused check, a lock or a lost connection is not one.

**A mutation that calls a command written in Zig keeps nothing.** A command may have done
more than its transaction undid, so it runs once.

## Limits

- PostgreSQL's log names a kept write but not its request, as for reads.
- For up to a minute after a column changes type, a value is read by the old type. Between
  `timestamp` and `timestamptz` that is no error, and an offset is dropped. Change such a
  column while nothing writes to it, or restart the server after.
- A write with a value PostgreSQL refuses is asked twice.

## Tests

| What | Where |
|---|---|
| A write is kept, and made once through new columns, changed types, a replaced table, lost statements and a lost connection | `test/mutation/kept_writes_e2e.py` |
| Behind PgBouncer, with and without its support for prepared statements | `test/operations/pooler_e2e.py` |
| What a like and a comment cost, beside v2 | `test/perf/photos.py` |
