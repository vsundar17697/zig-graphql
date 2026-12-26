# Changelog

## 0.1.0 (not released; `0.1.0-rc1` is a test of releasing it)

First version, under the [Apache License 2.0](LICENSE). What it serves and lacks:
[docs/standard.md](docs/standard.md).

Before you upgrade from a build of `main` made before 22 December 2026:

- **A read answers at most 5,000 rows, nested ones included, and 5 MB.** It was
  100,000 rows, and 32 MB for each root field. Over that it fails with the code `result-too-large` and asks
  for a smaller page. `PG_GQL_MAX_ROWS` and `PG_GQL_MAX_RESULT_BYTES` raise it.
- **A subscription that selects a remote join is one caller's.** Two users of a
  role whose own rules read no claim shared one read, so one could be sent what
  the service had answered the other. Builds of 23 December 2026 only.
- **One request can no longer exhaust memory or hold a worker.** A variable is
  counted wherever it is used, up to 262,140 values, `_entities` counts its rows
  times their fields, and comparing fields of one name is bounded. Over that a
  request is refused with `DocumentTooComplex`. Any earlier build: take this one
  if callers you do not trust can reach it.
- **A filter that fails no longer tells of a hidden row.** PostgreSQL may try a
  caller's condition before the role's rule or the tenant's, so one that fails on
  some values, such as `_like: "a\\"`, answered differently when a row the caller
  may not see held one. Any earlier build: take this one if callers you do not
  trust can write their own filters. See
  [decision 0042](docs/decisions/0042-failing-tells-nothing.md).
- **A busy server is still ready.** `/readyz` answered 503 while every database
  connection was in use, so an orchestrator could take servers away for being under
  load. Any earlier build: take this one if `/readyz` decides where requests go.
- **A nested insert may repeat what the role presets.** One whose link includes
  the tenant's column, or another the role presets, was refused with
  `LinkedColumnAssigned`. It is still refused where the two values differ.
- **The console is new, and the server can serve it.** `PG_GQL_CONSOLE_DIR` puts
  it at `/console/` on the management listener; archives and the image hold it.
  See [console](console/README.md).
- **Tenants may share tables.** One server serves them all and holds every read and
  write to the caller's tenant, and sends events and asynchronous actions under
  its name. Visitors who are not signed in see the tenants you call public. See
  [applications](docs/applications.md#tenants-that-share-tables). A
  `shared` project's `tenancy.json` has a new shape, with no list of tenants. Run
  `pg-gql setup` before the first start with event triggers.
- **Extensions.** `extensions` in the metadata adds sorting by distance for PostGIS
  and pgvector, text search with its rank, and `pg_trgm` similarity, and lets a
  project declare its own. Nothing changes until one is listed, but for PostGIS. See
  [applications](docs/applications.md#extensions).
- **Location needs no setting up.** A `geometry` or `geography` column can be sorted,
  paged and filtered by distance, shown smaller, measured, and boxed for a map. This
  adds fields such as `spot_distance` to a schema that has such columns;
  `{"name": "postgis", "only": []}` in `extensions` leaves them out. See
  [applications](docs/applications.md#location).
- **Servers can share cached answers.** With `PG_GQL_REDIS_URL` and `PG_GQL_REDIS_KEY`
  set, `@cached` answers are kept, encrypted, in a Redis or Valkey too. Without it, or
  when it is lost, each server uses its own memory as before. See
  [applications](docs/applications.md#cached-answers).
- A REST endpoint takes a `geometry` or `geography` from its URL, as GeoJSON.
- Writes that repeat cost PostgreSQL less than half of what they did: it keeps them
  prepared, as it does reads.
- Subscriptions that wait cost PostgreSQL a quarter of what they did: those that
  differ only in their parameters are asked about in one statement.
- A variable of type `Int`, `smallint` or `Boolean` may arrive as text (`"1"`,
  `"true"`), as browser storage and form fields hold it and as v2 takes it. It was
  refused.
- Importing reads more of v2: tables outside `public` are in the exported catalog
  (they were left out unless named), a volatile function is a mutation unless
  told otherwise, `custom_root_fields` of functions are kept, and a function may
  take an extension's type such as `vector`. An allow list is warned about, since
  it is enforced here even where v2 ignored it.
- A table whose name ends in `_aggregate` can be read; its root was taken for
  another table's totals.
- `GET /inconsistencies` no longer reports a computed field as a missing column.
- The management listener serves four connections at once, so one that sends
  nothing no longer holds up the next.
- **Text with a zero byte is refused.** PostgreSQL cannot hold one, and it was
  cut short there: a value stored so, or a claim compared so, was another value.
- Strings in documents may use `\u`, `\b` and `\f`, and be written as `"""` blocks.
- An aggregate over a `jsonb` column counts the column where the rows beside it
  select a `path` of it. It counted that part.
- A stored number beyond a double's range, such as `1e999`, is answered as
  written. It was `inf`, which is not JSON.
- An answer over 16 KB on a connection in steady use no longer waits up to 40 ms
  for the client to acknowledge its first part.
- Rows of a nested list that link to nothing further are inserted together, 100 to
  a statement, as v2 does, unless they carry `on_conflict`. A statement-level
  trigger on their table runs once for each statement, not once for each row.
- `PG_GQL_MAX_ROWS` no longer limits writes. `PG_GQL_MAX_WRITTEN_ROWS` does, still
  100,000.
- A request head that two HTTP parsers could frame differently is refused with
  400, and one too large with 431.
- Release archives run on any CPU of their architecture. They used the
  builder's own instructions before, and stopped with an illegal instruction on
  older machines.
- A `json` value stored with a key given twice is read with the last one, as
  `jsonb` would keep it. It failed the whole query before.
- A client at the connection limit that connects again the moment its last
  connection ends is no longer turned away.
- A request refused before its body was read (401, 411, 413 and others) no longer
  resets a client that is still sending: it gets the answer.
- Connections to the management listener no longer count against the public
  connection limit.
- A request whose head and body come in separate packets, as many clients send
  them, no longer waits up to 20 ms before it is noticed.
- Logs of the library name the module they come from: `warning(pg_wire): …`.
- Large results cost the server about a quarter of the CPU they did.
- A release server's memory no longer creeps up under steady load: it uses libc's
  allocator. Small requests take less memory with it (30 MB against 50), a run of
  815 KB answers more (79 MB against 41).
- A server that cannot start, as when its port is taken, stops the threads it had
  started before it frees what they use.
- PostgreSQL keeps repeated reads prepared, and spends about half the CPU on small
  ones. Its log no longer names the request for those.
- PgBouncer in transaction mode is tested and [documented](docs/applications.md#behind-pgbouncer).
- [Metadata can be changed a part at a time](docs/applications.md#changing-a-part)
  by name, and checked before it is activated: `POST /revision` with `changes`,
  `/revision/check`, and `pg-gql change`, `edit` and `show`.
- [Subscriptions](docs/applications.md#subscriptions), over WebSocket with the
  `graphql-transport-ws` protocol. Every role that may read may also subscribe;
  `"subscription_root_fields": []` in a grant takes it away. The importer carries
  v2's setting over, and allow-listed subscriptions.
- A request body may hold 1 MB, and `PG_GQL_MAX_REQUEST_BYTES` sets it. It was 64 KB,
  fixed. It may hold 65,535 values, 500 deep. More values in one statement than
  PostgreSQL takes now say so; they were reported as a lost connection.
- Memory taken by large answers is given back within seconds. A server that idled
  at 18 MB stayed at 212 after them.
