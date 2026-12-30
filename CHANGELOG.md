# Changelog

## 0.1.0 (not released; `0.1.0-rc1` is a test of releasing it)

First version, under the [Apache License 2.0](LICENSE). What it serves and lacks:
[docs/standard.md](docs/standard.md).

Before you upgrade from a build of `main` made before 22 December 2026:

- **A read answers at most 5,000 rows, nested ones included, and 5 MB.** It was
  100,000 rows, and 32 MB for each root field. Over that it fails with the code `result-too-large` and asks
  for a smaller page. `PG_GQL_MAX_ROWS` and `PG_GQL_MAX_RESULT_BYTES` raise it.
- **Deeply nested JSON no longer ends the server.** One request of 2 KB could: a value
  for a `jsonb` column with 257 objects or lists inside each other. So did reading a
  stored one, or an action or a remote schema that answered with one. Any earlier build:
  take this one if callers whom you do not trust can reach the server. JSON may now nest
  as deep as PostgreSQL stores it; the limit of 500 levels in a body is gone. In Zig the
  module `json_numbers` is now `json`. Write results with `pg_gql.json.text`:
  `std.json.Stringify` ends the process at such a value. See
  [decision 0055](docs/decisions/0055-no-json-is-too-deep.md).
- **On Linux, the C library takes nothing from the threads of a program that links it.**
  It took 256 KB from the stack of each, and as much memory, also of threads that never
  call it. A thread with a smaller stack could not start at all.
- **A table or a column that GraphQL cannot name no longer spoils the rest.** One such as
  `order-line` or `__EFMigrationsHistory` was published as it was, and GraphQL's own tools
  then refused the whole schema. Metadata that lists such a table, or grants such a column,
  is now refused and says which key gives it a name. What nobody asked for is left out, and
  the log says so. See [decision 0056](docs/decisions/0056-names-that-graphql-does-not-have.md).
- **A subscription that selects a remote join is one caller's.** Two users of a
  role whose own rules read no claim shared one read, so one could be sent what
  the service had answered the other. Builds of 23 December 2026 only.
- **A filter on part of a `jsonb` value keeps every key you wrote.** With
  `_contains: {status: $s}` and no value for `$s`, the key was dropped and the filter
  matched every row the role may read, in writes too. It is null now, as in v2. Any
  earlier build: take this one if you filter on `jsonb` with variables inside an object.
- **An error says what is wrong and where.** It was `invalid GraphQL selection:
  UnknownOutputField`; it is now v2's `field 'nope' not found in type: 'album'`, with
  the `path` and `code` that applications written for v2 read. A broken constraint is
  named. A failed sign-in has v2's code, such as `invalid-jwt`, and keeps its 401 or
  403. A REST problem document says the same in `detail`; a deadline is 503
  `deadline_exceeded`, and what another service refused without a code is 500
  `unexpected`. The last error of the C library is `<code>: <words>`. Code that matches
  the old texts must change. See
  [decision 0049](docs/decisions/0049-refusals-say-what-and-where.md).
- **A role's rules take every filter that a query takes,** on columns of every type, and
  may compare one column with another. They were limited to nine operators on
  integers, text, `uuid`, booleans and enums, and an import from v2 stopped at the rest.
  See [rules](docs/guides/permissions.md#rules).
- **Metadata that cannot be loaded says why,** whichever part of it is wrong. For
  `$.roles[0].select[0]` that is `'collection' is missing`, and for `$.pages[0]` it is
  `'log' has no primary key to order its pages by`. It is in the log, in `pg-gql` and in
  the answer to `POST /revision`. It was the name of an error, such as `InvalidGrant`,
  which is still there for programs.
- **Two tables whose operations would have one name are refused.** `update_todo_by_pk` is the
  update by key of `todo`, and that of a table `todo_by_pk`: the administrator's schema
  left the second out and said nothing. Name one of them in `collection_names`.
- **`row_filter`, `insert_check` and `update_check` are gone from a grant.** Write
  `{"column": {"_eq": value}}` in `predicate`, `insert_predicate` or `update_predicate`, and
  `{"_is_null": true}` for null. A project from the importer has them empty: import it
  again, or remove the empty ones alone with
  `jq 'walk(if type == "object" then with_entries(select((.key | IN("row_filter", "insert_check", "update_check")) and .value == {} | not)) else . end)'`.
  See [decision 0052](docs/decisions/0052-one-way-to-say-each-thing.md).
- **`/query`, `/mutation`, `/schema` and `/capabilities` are gone from the management listener.** They
  served NDC to administrators. Use `/v1/graphql`.
- **libpq must be 14 or later,** to build the server and to run it. A write takes two trips to
  the database, where it took four, and a tenant's three, where it took six. See
  [decision 0053](docs/decisions/0053-a-write-takes-two-trips.md).
- **Every project has a new `bundle` and `contract` digest.** Set `PG_GQL_CONTRACT` to the
  new one. The old one missed a relationship that a rule follows inside `_exists`: changing
  it changed no digest.
- **Slow services and slow clients no longer hold up everybody else.** Sixteen requests
  that waited for an action, for the rest of a body or for a client to read its answer
  stopped all others, `/healthz` too, for as long as they took. Now they wait without
  taking anybody's place, and health checks are answered in any case. When every
  connection is taken, the one idle for longest makes room for a new one, which used to
  be refused. Idle connections are therefore kept for 75 seconds, not 10.
  `PG_GQL_HTTP_WRITE_TIMEOUT_SECONDS` is how long a client may take nothing of its
  answer, no longer how long it may take for all of it. The server raises its limit on
  open files by itself, and may use two for each connection. In Kubernetes give it 1.5 GB
  at the most, where it was 1. Calls to actions, remote schemas and auth hooks take less
  memory, and twice as many can be made in the same time. An application of your own that
  starts the server should have the line `pub const std_options = server.std_options;`,
  which exports its logs and keeps its threads small. `server.logFn` is gone. See
  [decision 0054](docs/decisions/0054-who-waits-gives-up-its-place.md).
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
- **Requests that wait for a database connection get one in the order they came.** A
  later one was often served first, and under load some waited their five seconds
  (`PG_GQL_POOL_WAIT_MS`) and failed while others were answered at once.
- **A nested insert may repeat what the role presets.** One whose link includes
  the tenant's column, or another the role presets, was refused with
  `LinkedColumnAssigned`. It is still refused where the two values differ.
- **The console is new, and the server can serve it.** `PG_GQL_CONSOLE_DIR` puts
  it at `/console/` on the management listener; archives and the image hold it.
  See [console](console/README.md).
- **Tenants may share tables.** One server serves them all and holds every read and
  write to the caller's tenant, and sends events and asynchronous actions under
  its name. Visitors who are not signed in see the tenants you call public. See
  [tenancy](docs/guides/tenancy.md#tenants-that-share-tables). A
  `shared` project's `tenancy.json` has a new shape, with no list of tenants. Run
  `pg-gql setup` before the first start with event triggers.
- **Extensions.** `extensions` in the metadata adds sorting by distance for PostGIS
  and pgvector, text search with its rank, and `pg_trgm` similarity, and lets a
  project declare its own. Nothing changes until one is listed, but for PostGIS. See
  [extensions](docs/guides/extensions.md).
- **Location needs no setting up.** A `geometry` or `geography` column can be sorted,
  paged and filtered by distance, shown smaller, measured, and boxed for a map. This
  adds fields such as `spot_distance` to a schema that has such columns;
  `{"name": "postgis", "only": []}` in `extensions` leaves them out. See
  [extensions](docs/guides/extensions.md#location).
- **Servers can share cached answers.** With `PG_GQL_REDIS_URL` and `PG_GQL_REDIS_KEY`
  set, `@cached` answers are kept, encrypted, in a Redis or Valkey too. Without it, or
  when it is lost, each server uses its own memory as before. See
  [graphql](docs/guides/graphql.md#cached-answers).
- A REST endpoint takes a `geometry` or `geography` from its URL, as GeoJSON.
- A REST endpoint may name whatever `/v1/graphql` answers: also a page, an action, or a
  remote schema's field. A write of a remote schema was accepted and always failed.
- `_in` and `_nin` take a list of any length that fits the request. The list is one
  parameter of the statement, so PostgreSQL prepares one statement for all lengths.
- Update, delete and upsert conditions take every filter that a read takes: those on
  array columns and `ltree`'s lists were refused. A key may be `jsonb` or an array.
- Accepted as in v2, and refused before: `__typename` beside a mutation's fields, a
  column named twice in `update_columns`, `count(columns: null)`, a variable as the
  `ttl` of `@cached`, a null inside a list sent as a variable to an array column, a
  token whose times have fractions, `_inc` on a `real` or `double precision` column by a
  number of over 15 digits (`0.1 + 0.2` has 17 in JavaScript), and a whole number over 64
  bits written in the document, which a `numeric` column holds.
- Refused, and accepted before: a directive's argument given twice, and null in an
  extension's filter, which matched nothing.
- An imported role states the rows of each write, where they are not those it reads, so
  importing again gives other metadata that means the same.
- Metadata and catalog files may be 16 MiB. Over 1 MiB a server stopped with
  `StreamTooLong`.
- A server that stops says so to every WebSocket client. One it was answering at that
  moment was cut off without a word.
- A client of HTTP/1.0 that asks to keep its connection, such as `ab -k`, no longer hangs.
  Its connection closes after each answer.
- A stop no longer records an asynchronous action's call as failed when the handler takes
  longer than the ten seconds it waits. The call ends as unknown, or is sent again if the
  action is `idempotent`, as documented.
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
- One selection may ask for more than 50 aggregates. PostgreSQL refused the
  statement, as it does for v2 over 50 of one function.
- **A field may have a name of any length.** Two aliases over 63 bytes that began alike
  were one field in the answer. Any earlier build: take this one if you generate aliases.
- Rows nested in rows cost less: a page of 50 with an object two levels deep takes a
  third less time. So do long texts. See
  [decision 0051](docs/decisions/0051-rows-in-rows-come-bare.md).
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
- Release archives and the image hold the licences of others' work in them:
  [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md), and `licenses.txt` beside the
  console, which the server serves with it. `sbom.cdx.json` lists that work for scanners.
- The image is attested as the archives are: `gh attestation verify` says which commit it
  came from.
- PostgreSQL 19 is tested, as 16 to 18 are.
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
- PgBouncer in transaction mode is tested and [documented](docs/operations/scaling.md#behind-pgbouncer).
- [Metadata can be changed a part at a time](docs/operations/metadata.md#changing-a-part)
  by name, and checked before it is activated: `POST /revision` with `changes`,
  `/revision/check`, and `pg-gql change`, `edit` and `show`.
- [Subscriptions](docs/guides/subscriptions.md), over WebSocket with the
  `graphql-transport-ws` protocol. Every role that may read may also subscribe;
  `"subscription_root_fields": []` in a grant takes it away. The importer carries
  v2's setting over, and allow-listed subscriptions.
- A request body may hold 1 MB, and `PG_GQL_MAX_REQUEST_BYTES` sets it. It was 64 KB,
  fixed. It may hold 65,535 values. More values in one statement than PostgreSQL
  takes now say so; they were reported as a lost connection.
- Memory taken by large answers is given back within seconds. A server that idled
  at 18 MB stayed at 212 after them.
