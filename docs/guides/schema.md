# Tables, relationships and functions

## Metadata file

Use `PG_GQL_METADATA_FILE` to select tables and declare named relationships
from a version-controlled JSON file. Set this in place of
`PG_GQL_TRACKED_TABLES`.

```json
{
  "version": 1,
  "tables": ["album", "artist"],
  "relationships": [
    {
      "source": "artist",
      "name": "recordings",
      "target": "album",
      "kind": "array",
      "columns": [{"source": "artist_id", "target": "artist_id"}]
    }
  ]
}
```

Metadata tracks tables and views. A declared relationship can be
`object` or `array` and can join on multiple column pairs. It adds a field
alongside relationships inferred from foreign keys. Use `object` when the
target columns identify at most one row. Startup validates the metadata
against the available catalog before serving requests. To apply a new file, restart or
[activate it](../operations/metadata.md#activating-metadata).

The tracking list accepts bare public table names and qualified
`schema.table` names. For example, `["task", "archive.task"]` exposes
`task` and `archive_task`. To override the exposed name, add
`"collection_names": {"archive.task": "archived_tasks"}` to the metadata.
Use the exposed names in relationship and role declarations. The server rejects exposed-name collisions and derives
foreign-key relationships between tracked tables across schemas. Without a
tracking list, live discovery is limited to `public`.

## Serving tables without a metadata file

Set `PG_GQL_TRACKED_TABLES` to a comma-separated list of exact table or view
names in `public`. For example, `PG_GQL_TRACKED_TABLES=course,course_alias,review`
publishes those collections and derives foreign-key relationships between
them. Omitting the setting discovers all supported table and view relations
in `public`. Every selected column must have a supported type. Startup logs
the qualified column and PostgreSQL type for unsupported columns.

This setting selects collections at startup. All columns of each selected
collection participate in schema discovery. The application still needs
authentication and role-based access before serving application users.

## Tables, views and enums

- Tables, views and materialized views are tracked by name. A relation that
  PostgreSQL cannot write through offers no mutations, and a write grant on it
  stops startup. In a writable view, computed columns take no input.
- A PostgreSQL enum column is a scalar named for its type.
- `"enum_tables": ["colour"]` reads that table's text primary key at startup.
  Every column referencing it becomes the enum `colour_enum`. A changed value
  takes effect on reload, and is part of the bundle digest. A table that is
  empty, or whose keys are not GraphQL names, stops startup.
- Names follow the database: a table outside `public` is `schema_table`, and
  `collection_names` renames a tracked table. Two tables, types or root fields that
  would take one name stop startup: `update_todo_by_pk` is the update by key of `todo`,
  and that of a table `todo_by_pk`.
- A GraphQL name has letters, digits and `_`, and starts neither with a digit nor with
  `__`. A tracked table of another name, such as `order-line`, stops startup until
  `collection_names` names it, and so does a role's grant on such a column until
  `column_names` does. Columns that no role is granted, constraints, and tables found
  without metadata are left out, and the log says which. Rules may use such a column all
  the same.
- `column_names` (`{"todo": {"user_id": "userId"}}`) renames columns.
  Everything else in metadata then uses the new name, and the database keeps its
  own. A renamed table is read through a subquery, which PostgreSQL flattens.
- `root_fields` (`{"todo": {"select": "todos"}}`) renames root fields:
  `select`, `select_by_pk`, `select_aggregate`, `select_stream`, `insert`, `insert_one`,
  `update`, `update_by_pk`, `delete`, `delete_by_pk`.

## Filters

`where` takes conditions on a row's columns and on its related rows, joined by `_and`,
`_or` and `_not`. The operators of a column follow from its type, as in v2:

| Column | Operators |
|---|---|
| Any | `_eq`, `_neq`, `_gt`, `_gte`, `_lt`, `_lte`, `_in`, `_nin`, `_is_null` |
| `text`, `varchar`, `char`, `citext` | and `_like`, `_ilike`, `_similar`, `_regex`, `_iregex`, and each with `n` for its opposite, such as `_nlike` |
| `jsonb` | and `_contains`, `_contained_in`, `_has_key`, `_has_keys_any`, `_has_keys_all`, `_jsonb_path_exists`, `_jsonb_path_match`, and as text by `_cast: {String: {…}}` |
| An array | and `_contains`, `_contained_in` |
| `ltree` | and `_ancestor`, `_ancestor_any`, `_descendant`, `_descendant_any`, `_matches`, `_matches_any`, `_matches_fulltext` |
| `geometry`, `geography` | and those of [their type](#column-types) |
| An enum table's key | `_eq`, `_neq`, `_in`, `_nin`, `_is_null` |

[Extensions](extensions.md) add others. The same operators, with a few more, make a role's
[rules](permissions.md#rules). PostgreSQL does the comparing, so a filter fails
where a type has no such comparison: `json` has none, and `hstore` no order.

## Related rows and aggregates

An array relationship `books` also gives `books_aggregate`, both as a field and
as a filter (`count`, `bool_and`, `bool_or` with `predicate`, `filter`,
`distinct` and `arguments`). A role needs `allow_aggregates` on the target. Its
row filter applies to both; its row limit caps the rows returned, not what is
aggregated. A `jsonb` column takes a `path` argument.

## Writes

A row may be inserted with the rows it points at (`author: {data: ...}`) and the
rows that point at it (`books: {data: [...]}`), where the caller may insert into
them. Each is one statement in the request's transaction, at most 10,000 rows.
`update_<t>_many` takes a list of updates that run in order. A `returning`
selection may follow relationships; it reads the database after the write, under
the role's read rules. Native commands cannot yet use nested inserts,
`update_many` or a relationship in `returning`.

### Insert arguments

Use `insert_<table>(objects: …)` for one row or a list of rows and select
`affected_rows` or `returning` from the mutation response. If a client used
the legacy `object` argument, rename it to `objects` and move any selected
row fields under `returning`.

Use `insert_<table>_one(object: …)` for a single row returned directly.
It uses the same insert permissions, presets, and conflict handling as
the bulk mutation. An ignored conflict returns `null`.

## Column types

Columns take the scalar names v2 gives them: `Int`, `smallint`, `bigint`,
`Float`, `float8`, `numeric`, `String`, `bpchar`, `timestamptz` and so on.
Domains use their base type, arrays are lists of their element's type, and the
`citext`, `ltree` and `hstore` extensions are supported. `numeric` answers as a
string, and long decimals keep every digit both ways, including inside `jsonb`.
An array element may be null.
A variable may send an `Int`, `smallint`, `bigint` or `Boolean` as text (`"42"`,
`"true"`).

Any other type, extension and range types among them, is a scalar of its own
name, as v2 publishes it: it reads as PostgreSQL writes it to JSON, and is written
and compared as the type's text (`"(1,2)"`). A composite column is
`<type>_scalar`. None has `max` or `min`, which v2 offers for composite ones.
PostGIS `geometry` and `geography` are read and written as GeoJSON, with the
CRS and 15 decimal digits, as v2 does. They take `_eq`, `_in`, `_nin` and
`_is_null` (v2 fails `_in`; `_neq` fails in both, for PostgreSQL has no
`<>` for them), and `_st_contains`,
`_st_crosses`, `_st_equals`, `_st_intersects`, `_st_overlaps`, `_st_touches`,
`_st_within`, `_st_d_within`, `_st_3d_d_within` and `_st_3d_intersects` on
`geometry`, `_st_intersects` and `_st_d_within` on `geography`, and `_cast` from
one to the other. PostGIS `raster` is not supported: tracking such a column
fails at startup and names it.

### PostgreSQL bigint and numeric

PostgreSQL `bigint` columns use the GraphQL `bigint` scalar. GraphQL
inputs accept a signed 64-bit integer or its decimal string. Responses
carry JSON integer tokens. Clients such as JavaScript that use
IEEE-754 doubles for JSON numbers need a lossless JSON decoder to preserve
values outside their safe integer range. Update existing variable
declarations for these columns from `Int` to `bigint`.

PostgreSQL `numeric` columns use the GraphQL `numeric` scalar. Send
fractional inputs as decimal strings to preserve precision. Integer inputs
are also accepted. Reads, mutation returning fields, and per-column
aggregates return decimal strings or null. Change existing `Float` variable
declarations for these columns to `numeric`. Integer averages and `bigint`
sums also return `numeric`. A sum of `smallint` or `integer` values returns
`bigint`. Each aggregate exposes only the column types it supports. Numeric columns
also support `stddev`, `stddev_pop`, `stddev_samp`, `variance`, `var_pop`,
and `var_samp`. PostgreSQL evaluates these functions, including their
empty-set and sample-size rules.

## Functions

`functions` in the metadata exposes SQL functions that return rows of a tracked
table: `{"name": "search_item"}`, with `"exposed_as": "mutation"` for one that
writes, and `"session_argument"` naming a `json` argument that receives the
caller's session variables. The rows take that table's filters, ordering,
relationships and permissions. A role that may read the table may call its query
functions; a mutation function must be listed in the role's `functions`. A
volatile function must be a mutation, and overloaded functions are refused. An
array argument takes a list or its text form. `"root_fields": {"function": "find",
"function_aggregate": "find_totals"}` gives its root fields other names. An operator's call reaches a
session argument with the `admin` role only, not with request headers.

## Computed fields

`"computed_fields": [{"source": "item", "name": "label", "function": "item_label"}]`
publishes a function of a table's row as a field of that table. It must be
`STABLE` or `IMMUTABLE` and take the row first. One that returns a single value
and takes nothing else reads like a column: it can be selected, filtered,
ordered and aggregated. One with further arguments takes `args` and can only be
selected. One that returns rows of a tracked table is a list, with that table's
arguments and permissions. A role lists value fields among its `columns`; a
row-returning field needs only the role's grant on the table it returns.

Unlike v2, fields with arguments are not aggregated, sums and averages type a
computed number as they do a column, rows cannot be filtered by the rows a
computed field returns, and computed fields take no session argument.

## Native queries

`logical_models` declares the shape of rows, and `native_queries` publishes SQL
that returns that shape as a root field:

```json
"logical_models": [{"name": "hit", "fields": [{"name": "id", "type": "integer", "nullable": false}]}],
"native_queries": [{"name": "find_hits", "returns": "hit",
  "sql": "SELECT id FROM item WHERE name ILIKE {{q}}",
  "arguments": [{"name": "q", "type": "text"}]}]
```

`{{name}}` is always bound as a parameter. The SQL runs inside a subquery, so it
cannot hold a data-modifying statement, but any function it calls runs with the
server's database role: treat it as operator code. At startup the database
reports the column types without running the query, and a missing or retyped
column stops the load. A role reads a native query through a `select` grant
naming the logical model, with the same columns and row predicate as a table.

Unlike v2, a role cannot filter or order by columns it was not granted. Logical
models have no relationships or arrays, and tenant projects refuse native queries.
