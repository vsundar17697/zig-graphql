# 0038: Extensions are declared, and only name what PostgreSQL has

Status: accepted and implemented, 24 December 2026. PostGIS no longer needs listing,
and measures can be filtered and paged by: [0041](0041-postgis-is-native.md).

An application needs types and functions the engine does not know: distances,
vectors, text search. Each could be built into the engine, or something could
let them be added.

## Decisions

**An extension is a description in JSON, not code.** It names a PostgreSQL type
and, for columns of it, *measures* (a number from the column and a value, such as
a distance) and *filters*. The engine makes the fields, the ordering, the
documentation and the SQL. Loading code was the alternative: it would run with
the server's authority, past every permission, and a new one would need a build.

**It names functions and operators, and cannot hold SQL.** Each name is looked up
in the catalog at start, in the PostgreSQL extension or the schema it is said to
be in, for the column's exact type. What is missing, writes, or returns something
else stops the server. A caller's value is a parameter, cast to the type found.
An application that needs logic of its own writes a SQL function and names it.

**The four that are built in use the same format**
([files](../../src/schema/extensions)), so what they need, any other can have.

**A project lists the ones it wants.** Turning them on because the database has
`pg_trgm` would add fields to every text column, and the API would change when a
database administrator installs something.

**A measure is read as its column.** In the query's internal form it is the column
with something done to it, so the column's grant, the row rules, the masks of
composed roles and the tenant apply with no rule of their own. A new kind of
field would have needed each of them again, and one forgotten would leak: a few
distances locate a point.

**`<column>_<measure>`, beside `order_by` as v2 has it.** Changing `order_by: {loc:
asc}` to take a distance would break v2's queries. A name the table already uses
stays the table's.

**The ordering is written on the bare column,** `ORDER BY loc <-> $1 LIMIT n`, which
is the only form GiST and HNSW indexes answer.

## Limits

- `<table>_page` refuses to order by a `vector`'s distance. Use `limit` and `offset`.
- A measure cannot be aggregated.
- An HNSW index looks at a number of rows, then applies the filters and the
  caller's row rules, so it can return fewer than `limit`. That is pgvector's
  nature, and never shows a row that is not the caller's. See
  [applications](../applications.md#extensions).
- Text search uses the database's own language setting.
- The importer declares none: v2 has nothing like it.

## Tests

| What | Where |
|---|---|
| Order, distance, rank, similarity and filters equal hand-written SQL, on PostGIS, pgvector, text search and `pg_trgm`, and the plan uses the extension's index | `test/types/extensions_e2e.py` |
| A role that may not read the column can neither show, order nor filter by it; a composed role gets null and no order for a cell it is not shown | `test/types/extensions_e2e.py` |
| The same below GraphQL's own validation: the policy refuses each use | `src/executor/select_policy.zig` |
| A tenant that shares tables gets the similarity and matches it would in a database of its own | `test/cli/shared_rows_e2e.py` |
| Relationships, totals, REST, subscriptions, what a write returns, and a declaration of the project's own | `test/types/extensions_e2e.py` |
| A missing extension, function or column, one that writes, one that returns something else, and SQL in a name are refused | `src/schema/extension.zig`, `test/types/extensions_e2e.py` |
| Values are parameters, names come from the schema, and the ordering stays on the bare column | `src/sql_gen/root.zig` |
| Nearest places cost the database what hand-written SQL does, and no pull request makes them slower | `test/perf/places.py`, `test/perf/compare.py` |
| Nothing is added that a project did not list | `test/types/extensions_e2e.py` |
