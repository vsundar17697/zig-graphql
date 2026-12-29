# Assessment, 29 December 2026

[Overview](../../view.html) · [What is tested](../testing.md) · [The market](../feature-comparison.md) · [Decisions](../decisions/README.md)

Of the whole project at `fde957c`, and of what the branch with this page changes. It
replaces the [review of 13 December](review.md), whose blockers are gone. *Measured* means
run for this page; the rest says where it is from.

**Judgment.** The design is right: one request becomes one SQL statement for each root, PostgreSQL
writes the JSON, and permissions are conditions in that statement. Its recurring fault was
one kind of knowledge kept in several places, which had drifted apart. That is where
nearly every bug below came from. It is ready for a pilot. It has not had real traffic or an
outside security review, and no test here replaces those.

## Against Hasura v2.50.3

### The same answers

*Measured*, both engines on the same rows. A case both refuse counts as agreement on
that, not as an answer.

| What is asked | Cases | Same answer | Refused by both | Different |
|---|---:|---:|---:|---:|
| Every operator on every type of column | 6,184 | 6,018 | 166 | 0 |
| Write filters and keys of every type | 4,960 | 4,364 | 596 | 0 |
| Random queries: filters, joins, order, pages, aggregates | 2,000 | 2,000 | 0 | 0 |
| Joins of every kind | 152 | 135 | 17 | 0 |
| Long names, many aggregates, nested rows | 19 | 19 | 0 | 0 |

Beside these, 323 refused requests have v2's words, place and code, but for listed differences, and 2,036
permission rules let the same rows through in 3,629 sessions. A check that compares with null is
the exception, on purpose.

`numeric` counts as the same where v2 gives a number and pg-gql a string. The differences
that are on purpose are in [importing](../importing.md).

v2 fails, and pg-gql answers: `_in` on `jsonb` and array columns, two `order_by` on one
aggregate relationship, and more than fifty aggregates of one function.

### Speed

*Measured* on an Apple silicon Mac, both with 16 connections to the same PostgreSQL 16. v2 ran in
Docker beside PostgreSQL. pg-gql ran outside, and paid 0.25 ms to fetch 1,000 rows through the
port. Hosted machines give other figures, so compare within a row.

| | One at a time, p50: v2 | pg-gql | 16 at once, a second: v2 | pg-gql | p95 of those: v2 | pg-gql |
|---|---:|---:|---:|---:|---:|---:|
| One row by key | 0.78 ms | 0.23 ms | 4,264 | 16,890 | 6.4 ms | 1.4 ms |
| 50 rows | 0.99 ms | 0.33 ms | 2,910 | 12,900 | 9.3 ms | 1.9 ms |
| 50 rows, each with its maker | 1.08 ms | 0.34 ms | 3,150 | 12,044 | 8.8 ms | 2.1 ms |
| 20 rows, each with a list | 1.13 ms | 0.33 ms | 3,012 | 12,815 | 9.5 ms | 1.9 ms |
| **1,000 rows** | **2.28 ms** | **2.80 ms** | 1,824 | 2,633 | 15.1 ms | 10.5 ms |
| Upsert | 1.98 ms | 1.90 ms | 2,754 | 3,715 | 9.2 ms | 5.9 ms |
| Insert, read back with a join | 4.28 ms | 2.18 ms | 1,928 | 3,097 | 12.7 ms | 7.1 ms |

- **v2 is ahead on one large answer at a time.** Beside the port, pg-gql turns each `numeric` to text to
  keep its digits, and reads the answer through to check and count it.
- **An answer of 800 KB is a draw:** 22.8 ms and 21.9 ms, with 5.4 and 6.6 ms of the engine's CPU.
  PostgreSQL does the work there, and nothing in either engine will change that much.
- **Memory** after `baseline.py`: 177 MB and 41 MB.
- **The weekly run on GitHub has v2 ahead on writes at p95** (a like 19 against 59 ms, 28 December). That
  was not seen here, where pg-gql was ahead. A shared disk is the likely reason, and is not
  proven: watch the next runs.

### Features

[The market, feature by feature](../feature-comparison.md) has the table. What v2 has and
pg-gql does not: other databases than PostgreSQL, and scheduled jobs. What pg-gql has and v2 lacks or
sells: vector search without SQL, rate limits, a shared cache, replicas, tenants that share
tables, and single sign-on for operators.

v2 has years of production behind it. pg-gql has none, and that outweighs every row above
for whoever cannot afford to be first.

## What was wrong, and is not now

| Found | Now |
|---|---|
| **A variable left out inside a `jsonb` filter matched every row,** in writes too | It is null, as in v2 |
| **Two aliases over 63 bytes that began alike were one field** | Any name answers ([0051](../decisions/0051-rows-in-rows-come-bare.md)) |
| A relationship nested in itself could hide the outer table from a rule's condition | Inner tables are named by depth ([0050](../decisions/0050-rules-take-what-filters-take.md)) |
| A digest did not change with a relationship that a rule follows in `_exists` | It does |
| Rules took nine operators on five types, so an import from v2 stopped at the rest | They take what a query takes |
| Operators were listed in four places | One table, `src/schema/operators.zig` |
| Errors were names such as `UnknownOutputField` | v2's words, path and code ([0049](../decisions/0049-refusals-say-what-and-where.md)) |
| Metadata that could not be loaded named an error and not the entry | The entry, its place and the reason |
| An object relationship cost a list for each row | It is one row: up to 46% less of PostgreSQL's CPU and 58% less of the engine's |
| `main` had been failing in CI since a comment in a seed whose hash is pinned was edited | Fixed |
| CI ran its suites as one chain, where the first failure hid the rest | Five jobs, by folder, that run all and list what failed |

## Trade-offs, and whether they still hold

| Choice | Gives | Costs | Verdict |
|---|---|---|---|
| PostgreSQL writes the JSON | One round trip, little memory | The engine must read the text again to rename and count | Keep. The copy is now in whole spans |
| One statement for each root | Simple, and roots fail alone | Two roots may see two moments of the data | Keep, and say so |
| The SQL is made once to check a request and again to run it | A bad request never takes a connection | Nothing that could be measured | Keep |
| `numeric` as a string | No digit is lost | A client of v2 must parse it, and a cast for each value | Keep. It is the one difference every client meets |
| 5,000 rows and 5 MB for a read | One request cannot take the server's memory | Large exports need pages | Keep |
| Rules compiled when metadata is loaded | A bad rule is found then, and requests only fill gaps | Loading does more | Keep |
| A check that compares with null refuses the write | Nothing slips by a rule | v2 writes it, so an import must be read through | Keep. The importer names each |
| libpq, not a client in Zig | TLS and sign-in that others maintain | A C dependency | Keep |

## What I would do next, in order

1. **Run a pilot with real traffic,** and an outside security review. Neither can be had from tests.
2. **Decide on `/query` and `/mutation`.** They serve the NDC format to operators only, take 700
   lines to read, and are barely documented. Drop them before 0.1.0 unless somebody uses them.
3. **Drop `row_filter`, `insert_check` and `update_check`** before 0.1.0. `predicate` and its like say the same.
4. **Find out about the weekly run's writes.** Record how long the disk takes to flush beside them.
5. **Split `importer/convert.zig`** (2,600 lines) and `http_server/server.zig` (2,100) when they are next changed,
   not for its own sake.

## What this did not cover

- Not run here: the pilots Todo and UW Flow, the photos application in a browser, `pooler_e2e.py`,
  and the console, container and Kubernetes suites. CI runs them, the last two when packaging
  changes.
- No figure is from hosted hardware, or from a database larger than memory.
- The market's other engines were not run.
