# 0051: Rows in rows come bare, and any name may be asked for

Status: accepted and implemented, 29 December 2026. Found while measuring where the time of
a read goes, and by asking for what no name of PostgreSQL's can hold.

PostgreSQL writes the JSON of a read ([0003](0003-json-shaping-sql-in-generator.md)). Each
object relationship, a post's author for one, came as `{"rows": [{…}], "aggregates": …}`,
for the engine to unwrap: a list built for one row, for each row of the page. The engine then
copied the answer byte by byte. Both cost more than finding the rows.

`row_to_json` names its keys by columns, and PostgreSQL cuts a column's name to 63 bytes.
Two longer aliases that began alike became one, so a field was missing from the answer and
nothing said so. A function takes at most 100 arguments, so more than fifty aggregates of
one kind failed, as they do in v2.

## Decisions

**A relationship is answered as what it is:** an array, an object or null, where the server
asks for GraphQL. The root stays a row set, as do aggregates.

*Not for everyone.* The C library, commands and `/query` publish the row set at every level,
as the NDC specification has it. `ndc_ir` marks a nested read `bare`, and `planRead` marks
them; `planDocument` does not.

*Not the whole answer from PostgreSQL*, as v2 does it. The engine still has to count the rows
of all levels against the limit, and to add type names, so little more would be saved.

**What is right already is copied in one piece.** `graphql_schema/shape.zig` compares the
text with what the selection says must stand there, and writes only where the two differ. The
inside of a long string is looked through a vector at a time.

**A key that is no column name is given one, and written beside it.** Only a selection with
such a key uses `json_build_object`, in pieces of fifty, for its rows. It takes a quarter
longer than `row_to_json`, so the rest do not.

**An answer's size is its bytes,** by `pg_column_size`, not the length of its text, which had to be
made for that alone.

## What it is worth

ReleaseSafe, macOS on Apple silicon, PostgreSQL 16, against the commit before this branch.
The middle of five rounds.

| Read | Time of a request | PostgreSQL's CPU | The engine's CPU |
|---|---|---|---|
| By primary key | 0.26 to 0.26 ms | 0.04 to 0.04 ms | 0.05 to 0.05 ms |
| 50 rows, each with its maker | 0.55 to 0.50 ms | 0.17 to 0.13 ms | 0.13 to 0.09 ms |
| 50 rows, two objects deep | 0.82 to 0.56 ms | 0.35 to 0.19 ms | 0.23 to 0.10 ms |
| 20 rows, each with a list | 0.51 to 0.48 ms | 0.13 to 0.13 ms | 0.08 to 0.07 ms |
| 1,000 rows of eight columns | 2.92 to 2.49 ms | 1.45 to 1.37 ms | 0.92 to 0.78 ms |
| 50 texts of 10 KB | 3.17 to 1.77 ms | 1.58 to 1.15 ms | 1.33 to 0.60 ms |

## Limits

- PostgreSQL returns at most 1,664 columns, so no selection of one table has more fields.

## Tests

| Rule | Test |
|---|---|
| Long keys of rows, relationships, writes and aggregates answer as v2's do; so do nested rows that are missing | `test/query/shape_compare.py` |
| More than fifty aggregates of one kind | `test/query/shape_compare.py` |
| What the one pass writes is what the tree would be, whatever is damaged | `src/graphql_schema/shape.zig` |
| The C library and `query_builder` keep their row sets | `test/integration/graphql_query_test.zig`, `test/integration/query_builder_test.zig` |
| Rows of all levels count against the limit | `test/operations/limits_e2e.py` |
