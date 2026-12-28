# PostgreSQL extensions, search and location

`extensions` in the metadata adds what a PostgreSQL extension can compute from a
column: a distance to sort by and to show, a rank, a filter. Each entry is by
name, and adds nothing until it is listed. PostGIS alone needs no listing
([below](#location)):

```json
"extensions": [{"name": "vector"}, {"name": "text_search"},
               {"name": "pg_trgm", "only": ["place.name"]}]
```

```graphql
query ($here: geography!) {
  place(order_by: {spot_distance: {to: $here}}, limit: 10) {
    name
    spot_distance(to: $here)
  }
}
```

| Name | On columns of | Adds to `<column>` |
|---|---|---|
| `postgis` | `geometry` | `_distance(to:)`, in the units of its coordinates |
| | `geography` | `_distance(to:, by:)` in metres, by `sphere` (default, uses the index) or `spheroid` (exact, as `ST_Distance`) |
| | both | `_area` and `_length`, in those units or metres |
| `vector` | `vector` | `_distance(to:, by:)`, by `cosine` (default), `l2` or `negative_inner_product`. `to` is a list of numbers or the type's text, and so is a value written to the column |
| `text_search` | `tsvector` | the filter `_matches: "cat -dog"`, read as `websearch_to_tsquery` reads it, and `_rank(query:, by:)`, by `frequency` (default) or `cover_density` |
| `pg_trgm` | `text` | the filter `_similar: "jon smith"`, and `_similarity(to:)`, from 0 to 1 |

In `order_by` each takes the same arguments and a `direction`. A distance puts the
least first, a rank or similarity the greatest. In `where` each takes them with `_gt`, `_gte`, `_lt` or `_lte`:
`{title_similarity: {to: "smith", _gte: 0.4}}`. `only` keeps an entry to the
columns it names, as `<table>.<column>`. A name the table already has stays the
table's. Whoever may read the column may use these, and nobody else: a composed
role sees null for a cell it is not shown. [`<table>_page`](pagination.md#cursor-pages) orders by them too, but not by a
`vector`'s distance: its index may skip rows, so a list would end early.

**Indexes.** The database answers these from the usual ones, if you make them:
`USING gist (spot)`, `USING hnsw (embedding vector_cosine_ops)` (one for each `by`
that you use, ascending), `USING gin (body)`, `USING gin (name gin_trgm_ops)`. An
HNSW index is approximate: it looks at `hnsw.ef_search` rows (40), and then applies
filters and the caller's row rules, so a query can answer fewer rows than its
`limit`, and never a null one. Raise it, or with pgvector 0.8 set
`hnsw.iterative_scan = 'strict_order'`, for the server's database role with
`ALTER ROLE … SET`. Text search uses the database's `default_text_search_config`:
set it to the one the `tsvector` was made with.

## Location

A `geometry` or `geography` column has what is in the table above with nothing
listed. `{"name": "postgis", "only": ["place.spot"]}` narrows it, and `"only": []`
leaves it out.

```graphql
query ($here: geography!, $more: String) {
  place_page(first: 20, after: $more,
             where: {spot_distance: {to: $here, _lte: 5000}},
             order_by: {spot_distance: {to: $here}}) {
    items { name spot_distance(to: $here) }
    nextCursor
  }
  district { name outline(simplify: 0.001, digits: 5) middle: outline(centre: true) }
  place_aggregate(where: {open: {_eq: true}}) { aggregate { extent { spot } } }
}
```

- **Nearest first, page by page.** No row is repeated or skipped, also among equal
  distances. A cursor is for the point it was made with. Each page is read from the
  nearest again, so the hundredth costs a hundred times the first.
- **`_lte` and `_lt` use the index.** `_gt` and `_gte` read what the rest of the
  filter leaves. `_st_d_within` stays as v2 has it.
- **A smaller shape.** `simplify` leaves out points that move an outline by less than
  it says, in the units of the coordinates: 0.001 of a degree is about 100 m.
  `digits` rounds coordinates: 5 is about a metre. `centre` answers the middle alone,
  which can lie outside a crescent. A shared border may come apart once simplified.
- **`extent`** is the box around the rows found: `[west, south, east, north]`, as a map
  library takes it, or null. Rows on both sides of the 180th meridian give a box
  round the world.
- **Make the index**: `CREATE INDEX ON place USING gist (spot)`. The server warns at
  start of a location column without one in a table of 1,000 rows or more.

## Declaring your own

An entry with `types` declares one. It names functions and operators
that are in the database, and holds no SQL:

```json
{"name": "compass", "schema": "public", "types": [
  {"type": "geometry",
   "measures": [{"name": "bearing", "argument": "towards",
                 "methods": [{"name": "azimuth", "function": "bearing"}]}]}]}
```

A measure is a function or an operator of the column and a value of the same type
that returns `real` or `double precision`; with `"argument": null`, a function of the
column alone. A method's `"within": {"function": "st_dwithin"}` names the function of
column, value and number that answers `_lte` from an index.
`"approximate": true` keeps a measure from ordering pages. The first of its `methods` is the
default, and `"highest_first": true` turns its order around. `"filters"` lists those that
return `boolean`, each with a `name`. `"through"` names a function of text that prepares
the value, as text search has. `"requires"` names the PostgreSQL extension that
holds them, in whichever schema it is; otherwise `schema` does. The server does
not start if one is missing or `VOLATILE`. The built-in ones are written the same
way: [files](../../src/schema/extensions), [why](../decisions/0038-extensions-are-declared.md).
