# 0055: No JSON is too deep

Status: accepted and implemented, 30 December 2026.

## Context

One request of 2 KB ended the server for everybody. It took a `jsonb` value of 257 objects,
one inside the other, and no more rights than to filter by such a column. The JSON writer of
Zig's standard library ends the process at the 257th level. A row that another program had
stored that deep did the same each time it was read, and so did the answer of an action or
of a remote schema.

Behind this lies a second trap. The standard library's parser builds a tree of any depth,
and what walks a tree calls itself for each level until the stack is full. How soon depends
on the thread: the server's have 16 MB, and a C caller's may have far less.

## Decisions

**One module, `json`, reads and writes all JSON.** Zig's writer is not used elsewhere, nor
its parser for a value of any kind. `docs/decisions/check.py` fails CI where they are.

**A tree is at most 200 levels deep. What lies deeper stays text.** It is checked, and
written again as it was read, without white space, so the value comes back whole. The engine
never looks that far in: rows nest 64 deep at most, at three levels each. Code that walks a
tree therefore needs no thought of its depth. The parser itself keeps its place on the heap,
not on the stack, of which a C caller's thread may have little.

**The writer has no limit of its own.** Trees are bounded where they are made.

**Metadata deeper than 200 levels is refused,** and says so, because a rule has to be
understood to the end.

**A request body has no limit on its depth.** It was 500, which came too late to help. A body
holds at most 65,535 values, and that bounds its depth too. PostgreSQL has a limit of its own,
about 14,000 levels by default. Past it that request alone fails, with `54001`.

## Not chosen

- **A limit where requests come in.** Stored rows and the answers of services come in
  elsewhere. Parts that are each within a limit also add up, as when rows are joined to
  what an action answered.
- **Refusing what is deeper.** v2 serves it, and one such row would fail every list it is in.
- **The standard writer, where a value is surely shallow.** The next caller would get it
  wrong, and it would be a second way to do the same ([0052](0052-one-way-to-say-each-thing.md)).
- **A build without safety checks,** where that writer has no limit. The checks turn mistakes
  in memory into a stop, and the second trap would remain.

## Limits

- A key given twice more than 200 levels deep is not refused. `jsonb` keeps the last one.
- Code of your own that uses `std.json.Stringify` on a result can still end your process.
  `pg_gql.json.text` cannot.

## Tests

| What | Where |
|---|---|
| 3,000 levels read, compared, written, sent to services and answered by them, delivered as events, held open, and in a token; the server lives on and the value is whole | `test/http/deep_json_e2e.py` |
| The same tree and the same text as the standard library makes, for any document that it reads; deeper parts as they were | `src/json/root.zig` |
| A C caller's thread with 256 KB of stack, in the optimized build | `test/integration/session_test.zig` |
| The library takes none of the stack of a program's threads | `test/embed/consumer.c` |
| A value too deep for where it stands is refused in words | `test/http/graphql_http_e2e.py` |
