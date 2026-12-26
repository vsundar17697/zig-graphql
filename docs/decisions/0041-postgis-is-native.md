# 0041: Location needs no setting up

Status: accepted and implemented, 26 December 2026. Changes two decisions of
[0038](0038-extensions-are-declared.md).

PostGIS had v2's filters, and distance once a project listed it. The owner asked for
it natively: a project with a location column should have what a map or a "near me"
list needs.

## Decisions

**PostGIS is on where a spatial column is.** [0038](0038-extensions-are-declared.md) has
a project list each extension, because `pg_trgm` would add fields to every text
column. A `geometry` column exists for one purpose, so it has already asked. It only
adds, gives way to a name the project uses, and `"only": []` leaves it out. The other
extensions still have to be listed.

**A measure can be compared with a number.** Pages need "farther than the last row", and
people need "within 5 km". Both are the same comparison, so it was built once, for every
measure: ranks, similarities and areas have it too. A caller may use it where they may
read the column, as before.

**"Within" is answered by the index.** `distance <= 5000` alone reads every row. The
declaration names the function that means the same (`ST_DWithin`), and on the same
sphere as the distance shown, so that the filter and the number agree.

**Pages order by distance; not by an approximate one.** An HNSW index stops after some
rows, so the page after the last it saw would be empty and look like the end.

**The tie-break is applied outside.** A page's order ends with the primary key. Before
version 17 PostgreSQL reads what is nearest from an index only if nothing else is
ordered by, so each page sorted the whole table. The statement now takes the nearest
rows and all those level with the last, and orders those.

**Smaller shapes are arguments of the column,** `outline(simplify:, digits:, centre:)`,
so its grant covers them.

**A box is four numbers,** not GeoJSON: it is what map libraries fit a view to.

**The missing index is a warning of the server, not of `pg-gql plan`.** The plan compared
two files and has no database to ask. An index is not part of the snapshot either, or
making one would be reported as drift.

## Limits

- A page is read from the nearest again: a hundredth costs a hundred times the first.
- A table with computed fields, and a function's rows, keep the slower order when
  something follows the distance.
- No map tiles, `raster`, routing or geocoding: a function can serve the first.

## Tests

| What | Where |
|---|---|
| Pages by distance hold every row once, both ways, with ties, nulls and a role's own rules, on the index | `test/types/extensions_e2e.py` |
| Each bound equals SQL by hand on the plane, the sphere and the spheroid, on the index, also in a write and over a relationship | `test/types/extensions_e2e.py` |
| A role without the column cannot filter or page by its distance; a composed role learns nothing of a cell it is not shown | `test/types/extensions_e2e.py` |
| Simplified, rounded and centred shapes, area, length and the box equal SQL by hand, also in what a write returns | `test/types/extensions_e2e.py` |
| On with nothing listed, narrowed, left out, not installed, and beside a declaration of the same name | `src/schema/extension.zig`, `test/types/extensions_e2e.py` |
| The warning names the columns without an index and no others | `test/types/extensions_e2e.py` |
| v2's spatial queries still answer as v2 does | `test/types/spatial_compare.py` |
| "Nearest" with a tie-break and "nearest within" cost what SQL by hand does | `test/perf/places.py`, `test/perf/compare.py` |
