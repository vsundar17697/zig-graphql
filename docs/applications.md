# Building an application

An application owns its executable. It depends on the `pg_gql` package,
registers its features and serves them with `pg_gql_server.run`. The stock
server is the same call with nothing registered.
[`examples/reservations`](../examples/reservations) is a complete one;
`scripts/app-test.sh` builds and tests it. [`examples/photos`](../examples/photos),
a small Instagram, needs no executable of its own: the stock server and a browser.

```zig
pub fn main(init: std.process.Init.Minimal) u8 {
    return server.main(init, .{ .modules = &.{reservations.module} });
}
```

`server.main` gives the executable `--help` (every `PG_GQL_*` setting with its
default), `--version`, and a one-line startup error with exit status 1.
`server.run` is the same without them, for hosts that parse their own
arguments.

## Commands

A `Module` lists commands. A `Command` declares its mutation field, scalar
arguments and results, the roles that may call it, the session claims it reads
and a handler. Startup fails on a duplicate or missing module, a dependency
cycle, a name already in the schema, or an unknown role.

The handler gets an `engine.Context` and nothing else:

| Call | Effect |
|---|---|
| `read`, `write` | Generated CRUD under the caller's grants |
| `query` | One SQL statement. Row grants do not apply: review it as privileged code |
| `reject(code)` | Refuses with `errors[].extensions.code` |
| `claimInt`, `int`, `set` | Verified claim, argument, result field |

Every root of a mutation shares one transaction with the engine's deadline and
trace id. Any failure rolls all of it back, including a database error the
handler ignores. A handler cannot take a second connection or end the
transaction. It is trusted code with the process's authority.

Grant a role no generated write on the tables a command guards, so the command
is the only way in. Keep rules that need no I/O in their own files and test
them with `zig test`.

## Starting an app

```bash
pg-gql new my-app --engine path/to/pg-gql --isolation database
```

The choice is written to `project/tenancy.json` with the project's name. With
the domain in `project/metadata.json` and the deployment's settings, that is all
a project declares.

The app owns every file it gets. Later:

```bash
pg-gql upgrade my-app
```

`upgrade` replaces only files you have not edited. Where both you and the
starter changed a file, yours stays, the new one is written under
`my-app/.pg-gql/upgrade/`, and the command exits 2 until they match. `--engine`
repins the engine. Keep `.pg-gql/scaffold.json` in version control. A module
declares `.api`; the server refuses one written for another contract.

## Local development

With Docker and Zig installed, for a `database` project:

```bash
pg-gql dev my-app
```

This starts a PostgreSQL container for the app, applies `migrations/*.sql` in
name order and then `dev/seed.sql`, builds, and runs the app on 8080 with
management on 9000 (`--port`, `--management-port`). Data survives restarts.
Each file runs once; editing one that already ran is `StaleFixture`, and
`--reset` rebuilds the database. In another terminal:

```bash
pg-gql ops my-app
```

```bash
pg-gql call my-app reserveSeat --args '{"seat_id":7,"quantity":1}' --role member --session '{"x-hasura-user-id":"1"}'
```

`call` executes against the dev database. The generated secrets are in
`my-app/.pg-gql/dev.json`, which the starter's `.gitignore` excludes. This is a
development runner, not a migration tool for production.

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
  `collection_names` renames a tracked table. Two tables or types that would
  take one name stop startup.
- `column_names` (`{"todo": {"user_id": "userId"}}`) renames columns.
  Everything else in metadata then uses the new name, and the database keeps its
  own. A renamed table is read through a subquery, which PostgreSQL flattens.
- `root_fields` (`{"todo": {"select": "todos"}}`) renames root fields:
  `select`, `select_by_pk`, `select_aggregate`, `select_stream`, `insert`, `insert_one`,
  `update`, `update_by_pk`, `delete`, `delete_by_pk`.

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
name, as v2 publishes it: it reads as PostgreSQL writes it to JSON, is written
and compared as the type's text (`"(1,2)"`), and takes `_eq`, `_neq`, `_gt`,
`_gte`, `_lt`, `_lte`, `_in`, `_nin` and `_is_null`. A composite column is
`<type>_scalar`. None has `max` or `min`, which v2 offers for composite ones.
PostGIS `geometry` and `geography` are read and written as GeoJSON, with the
CRS and 15 decimal digits, as v2 does. They take `_eq`, `_in`, `_nin` and
`_is_null` (v2 fails `_in`; `_neq` fails in both, for PostgreSQL has no
`<>` for them), and `_st_contains`,
`_st_crosses`, `_st_equals`, `_st_intersects`, `_st_overlaps`, `_st_touches`,
`_st_within`, `_st_d_within`, `_st_3d_d_within` and `_st_3d_intersects` on
`geometry`, `_st_intersects` and `_st_d_within` on `geography`, and `_cast` from
one to the other. PostGIS `raster` is not supported: tracking such a column
fails at startup and names it. Row filters can only test an array column for null, and session variables filter
integer, text, `uuid`, boolean and enum columns.

## Extensions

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
role sees null for a cell it is not shown. [`<table>_page`](#cursor-pages) orders by them too, but not by a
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

### Location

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

### Declaring your own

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
way: [files](../src/schema/extensions), [why](decisions/0038-extensions-are-declared.md).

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

## Authentication

`PG_GQL_ADMIN_SECRET` is the operator's credential. To rotate it, set
`PG_GQL_ADMIN_SECRETS` to the new and old values (comma separated, at most
four), move callers over, then drop the old one.

Other callers are identified in one of two ways. Both need an admin secret.

**Tokens.** `PG_GQL_JWT_ISSUER` and `PG_GQL_JWT_AUDIENCE` are enough for a
provider with OpenID Connect discovery: its keys are found from the issuer, which
must be written exactly as the provider writes it, final `/` included. For any
other, add one of `PG_GQL_JWT_JWKS_URL`, `PG_GQL_JWT_JWKS_FILE` or
`PG_GQL_JWT_HS256_KEY`. [Settings by provider](../examples/auth/README.md) has a
local Keycloak to try. A JWK set accepts RS256, RS384, RS512, PS256, PS384,
PS512, ES256, ES384 and EdDSA (Ed25519). It is read at startup, which fails
without it, and again every `PG_GQL_JWT_JWKS_REFRESH_SECONDS` (60). When it
cannot be read the last keys stay, for at most an hour. A token that names a key
the set lacks is refused and asks for a refresh, at most one every five seconds.

`PG_GQL_JWT_AUDIENCE_CLAIM` (`aud`) names the claim the audience is read from.
Some providers' access tokens name the application in `client_id` or `azp`
instead.

The session is read from the object under `https://hasura.io/jwt/claims`.
`PG_GQL_JWT_CLAIMS` says otherwise, as v2's `claims_namespace`,
`claims_namespace_path`, `claims_format` and `claims_map` do:
`{"namespace": "https://idp/claims"}` or `{"path": "$.app['claims'][0]"}`,
either with `"format": "stringified_json"`, or a map that takes each variable
from its own place:

```json
{"map": {"x-hasura-allowed-roles": {"path": "$.roles", "default": ["user"]},
         "x-hasura-default-role": "user",
         "x-hasura-user-id": {"path": "$.sub"}}}
```

A map names the default and allowed roles, and only mapped variables are set. A
path with `"as": "list"` takes a single string as a list of one, for a provider
that names one role bare. A path that finds nothing, with no default, leaves its
variable unset, so a rule that needs it refuses the request.

**Where the token is.** A token arrives as `Authorization: Bearer`.
`PG_GQL_JWT_HEADER` says otherwise, as v2's `header` does:
`{"type": "Cookie", "name": "session"}` or
`{"type": "CustomHeader", "name": "X-App-Token"}`. A request carries one token;
two, in one place or two, are refused. `PG_GQL_JWT_ALLOWED_SKEW_SECONDS`
(0, at most 600) allows for an issuer whose clock differs.

A browser sends a cookie whichever site asked it to, so a request that proves
who it is by cookie needs an `Origin` listed in `PG_GQL_CORS_ORIGINS` unless it
is a `GET` or `HEAD`, which cannot write. A program that is not a browser sends
the header itself. Listed origins are told they may send credentials. A cookie
beside the admin secret is ignored.

**Several issuers.** `PG_GQL_JWT_PROVIDERS` replaces the variables above with a
list of up to eight, each with its own `issuer` and `audience`, and optionally one
of `hs256_key`, `jwks_url` or `jwks_file`, `audience_claim`, `claims`, `header`
and `allowed_skew`:

```json
[{"issuer": "https://a.example", "audience": "app"},
 {"issuer": "https://b.example", "audience": "app", "hs256_key": "...", "claims": {"namespace": "claims"}}]
```

Where the token was found and its `iss` pick the provider, and only that
provider's keys judge it.
Tenant membership is a pair of issuer and subject, so the same subject from
another issuer is another person.

**Webhook.** `PG_GQL_AUTH_HOOK` receives the request's headers, as headers
(`PG_GQL_AUTH_HOOK_MODE=GET`, the default) or as `{"headers": {...}}` (`POST`).
It answers 200 with `X-Hasura-Role` and the session variables, or 401; it is not
sent the query. It has
five seconds. A request with no admin secret always goes to the hook, so it
cannot be combined with tokens, tenants or `PG_GQL_UNAUTHORIZED_ROLE`.

Provider and hook URLs must be `https`, or `http` to the same machine. Unlike
v2, neither tokens nor the hook can make an administrator, and `audience` and
`issuer` are required. A hook's answer is reused only for the `max-age` it
gives, up to an hour.

## Role composition

A grant with `"columns": []` and write permissions is write-only. A permission
filter may use `{"_exists": {"_table": "t", "_where": {...}}}`.
`inherited_roles: [{"name": "n", "roles": ["a", "b"]}]` composes roles as v2
does: cells no parent shows read as null. The role gets an insert, update or
delete when every parent that has it states it alike. Where parents read
different rows, a write without a scope of its own may be left out, a write
returns only the columns its parents all show, and computed fields needing the
whole row are not offered. Writes publish the session as `hasura.user` for
triggers and row-level security; an administrator's carries only the role.

## GraphQL over HTTP

`/v1/graphql` is the only GraphQL path. `POST` runs any operation; `GET` runs
queries. Answers are `Cache-Control: no-store`, and those of 1 KiB or more are
gzipped for clients that send `Accept-Encoding: gzip`. A request body must not
be compressed.

A body may hold 1 MiB (`PG_GQL_MAX_REQUEST_BYTES`), 65,535 values, as many as
PostgreSQL takes in one statement, and lists or objects 500 deep. Over that it is
refused with 413 before it is read. The documents in it may hold 64 KiB in all, so
send data as variables, and a bulk load in parts. A variable counts wherever it is
used: together an operation's arguments may hold 262,140 values. So may
`_entities`: its rows times the fields asked of each.

**Batches.** A `POST` body may be an array of up to 10 requests. They run in
order, each in its own transaction, under one request deadline, and the answer
is an array in the same order with HTTP 200. One entry's errors stay in its
place. A batch that is malformed or too long runs nothing. Once the answers
reach `PG_GQL_MAX_RESULT_BYTES`, later entries are not run and say so. If the
response is lost, any of the writes may have committed.

**Persisted documents.** Metadata may declare documents by their text:

```json
"persisted": ["query($id: Int!) { todo_by_pk(id: $id) { title } }"]
```

A client then sends `extensions.persistedQuery` with `version: 1` and the
SHA-256 of the exact text in place of `query`, by `POST` or `GET`. Declaring a
document grants nothing, and clients cannot add one: an unknown hash answers
`PersistedQueryNotFound`, and clients such as Apollo's then send the text,
which runs but is not kept. Sending both requires them to match. Documents are
part of the bundle digest. This is not an allowlist: other text still runs, unless
[`allowlist`](#api-controls) is set.

## Subscriptions

```graphql
subscription { todo(where: {done: {_eq: false}}, order_by: {id: asc}) { id title } }
```

A subscription is a query that is read again every second and sent when its answer
changes. Every query root has one: lists, `_by_pk`, `_aggregate` and functions
that read. Permissions, tenants, page limits, the allow list and rate limits apply
as to the query. It selects one root field.

Clients connect to `/v1/graphql` by WebSocket with the `graphql-transport-ws`
protocol, as the `graphql-ws` package, Apollo's `GraphQLWsLink` and urql do.
Queries and mutations run over it too.

```js
import { createClient } from "graphql-ws";
const client = createClient({
  url: "wss://api.example.com/v1/graphql",
  connectionParams: async () => ({ headers: { Authorization: `Bearer ${await token()}` } }),
});
```

- **Who is connected.** The headers of the connection itself count, then those in
  `connectionParams`, which cannot replace them. A browser's page must be listed in
  `PG_GQL_CORS_ORIGINS`. Identity is proved again about every 22 seconds, so an auth
  hook is called that often for each connection. An expired token closes the
  connection with 4401 or 4403, and a changed role or claim with 1012.
- **After a disconnection** the client connects again and gets the whole answer,
  so nothing is lost. `graphql-ws` retries by itself, but not after 4401 or 4403
  unless `shouldRetry` says so: give it a function for `connectionParams`, as above,
  so that it sends a new token.
- **Changes** show the state, not each step: one undone within a second is not seen.
- **Cost.** Subscribers with the same document, variables, role, tenant and values
  of the claims their rules read share one read, unless the role can select a
  remote join. 1,000 clients on shared rows cost
  one query a second. 1,000 each on their own rows are 1,000 reads, on two database
  connections at most, and while nothing changes PostgreSQL is asked about up to 100
  of them in one statement. A log line `subscriptions are read one by one` says that
  such a statement failed; it is tried again after 30 seconds.

### Streams

```graphql
subscription { event_stream(batch_size: 100, cursor: {initial_value: {id: 0}}) { id body } }
```

`<table>_stream` sends each row past a cursor once, in the cursor's order: a batch
a second until there are no more, then new rows as they come. An empty batch is not
sent. `ordering: DESC` reads downwards, and `where` narrows it. The rules, columns
and row limit of the role apply.

- **The cursor is one column**, best a key that only grows. Rows that share the
  last value of a batch come with it, so a batch can be larger than `batch_size`.
- **A row changed behind the cursor is not sent again.** Follow a column that the
  change moves, such as `updated_at`, to see it.
- **A row committed late can be missed.** Two transactions may take keys 7 and 8
  and commit 8 first; a stream that has sent 8 does not return for 7. Use
  [event triggers](#database-events) where every row must be handled.
- **After a disconnection** `graphql-ws` asks again with the variables it was given.
  To go on from the last row instead, subscribe anew with its value.
- A client that lags gets every batch, only later. Clients that have got as far
  share one read, whatever `$variable` each started from.

| Setting | Default | |
|---|---|---|
| `PG_GQL_SUBSCRIPTION_INTERVAL_MS` | 1000 | Time between two reads |
| `PG_GQL_HTTP_QUEUE_CAPACITY` | 512 | Connections held, these included. Raise it, and `ulimit -n`, for more clients |

A connection holds up to 100 subscriptions and answers its requests one at a time.
A message is at most 64 KiB. The server pings every 25 seconds, so a proxy that
closes idle connections must allow longer than that, and must pass `Upgrade`. On
shutdown connections close with 1001, and clients move to another replica.

`/metrics` has `pg_gql_websockets_active`, `pg_gql_subscriptions_active`,
`pg_gql_subscription_queries_active` (reads after sharing),
`pg_gql_subscription_reads_total` and `pg_gql_subscription_updates_total`. A
statement that asks about many counts as one read, so few reads for many queries
are no sign of trouble.

## API controls

Metadata bounds what a role may ask. The administrator is exempt.

```json
{"allowlist": [{"query": "{ todo { id } }"}, {"query": "query Mine { todo { title } }", "roles": ["user"]}],
 "introspection_disabled": ["anonymous"],
 "limits": {"global": {"depth": 4, "nodes": 100, "batch": 5},
            "roles": {"anonymous": {"depth": 2, "requests_per_minute": 60}}}}
```

With `allowlist`, a role runs only the documents listed for it, over GraphQL and
REST endpoints alike. A document matches by structure: layout and `__typename`
are ignored, while names, aliases, field order and fragments count. An entry
without `roles` serves every role.

`depth` counts nested fields, a root field being 1. `nodes` is the cost of a
request: every selected field, with fragments spread and aliases counted.
`objects` counts only the fields with a selection, as v2's `node_limit` does.
None counts introspection, which `introspection_disabled` refuses outright. `batch`
caps the entries of one request, within the overall 10. `requests_per_minute`
counts operations per role, in fixed minutes of the database's clock, and also
covers typed commands. Replicas share the count, and each tenant has its own.
`timeout_seconds` ends a role's request sooner than the server's own time limit,
and never later: the database statement is cancelled and the answer says
`DeadlineExceeded`. A role's value replaces the global one, key by key.

`rate_key`, beside `requests_per_minute`, gives each value of the session
variables it lists a budget of its own, as v2's `unique_params` does:
`["x-hasura-user-id"]`. Requests without a value share one. `["ip"]` keys on the
address the connection is from. Behind a proxy, name the header it appends the
caller's address to in `PG_GQL_CLIENT_IP_HEADER` (`x-forwarded-for`): the last
entry counts, so what a caller writes before it does not. Without a proxy leave
it unset, or callers choose their own budget. Only a digest of the values is
stored.

When the count cannot be checked a limited role's request is refused with 503,
or admitted with `"limits": {"outage": "admit"}`. The server's database role
needs `SELECT, INSERT, UPDATE` on `pggql_control.rate`, and `DELETE` with a
`rate_key`, whose dead counters are removed. `pg-gql setup`
creates it ([0024](decisions/0024-one-budget-in-the-database.md)).

## Managing what is served

The metadata is one document, replaced whole or [a part at a
time](#changing-a-part). Either way all of a request applies or none of it
([0028](decisions/0028-one-replacement-and-native-controls.md)).

| For | Use |
|---|---|
| export the metadata | `pg-gql export <url> [revision]` |
| read or change parts of it | `pg-gql show <url> <path>`, `pg-gql change <url> <changes.json> --expect <revision>` |
| replace it | `pg-gql apply <url> <file> --expect <revision>` |
| reload after the database changed | `pg-gql reload <url> --expect <revision>` |
| what the database no longer has | `pg-gql inconsistencies <url>` |
| the SQL and plan of a query for a caller | `pg-gql explain <url> <request.json>` |
| saved operations | `pg-gql ops <app>`, `pg-gql call`, `GET /operations` |
| schema changes and data scripts | `pg-gql migrate`, `seed`, `baseline`, `rollback` |

An explain request is `{"query": ..., "variables": {...}, "session":
{"x-hasura-role": "user", "x-hasura-user-id": "u1"}}`; without `session` it is
the administrator's view. Nothing runs, and it needs the admin secret. A call to
`/v1/metadata`, `/v1/query`, `/v2/query` or another v2 management path is
answered 404 with what does the same here.

## Squashing migrations

```sh
pg-gql squash migrations 0001_orders.sql 0007_index.sql squashed
```

writes `squashed/`, a new migrations directory with that range as one file under
the last one's name. The source is left as it was; replace it once you have run
the new one against an empty database, since statements that cannot share a
transaction (a new enum value and its first use) fail only then. A database that
ran all the files runs nothing, a new one runs the combined file, and one part
way through is refused (`PartlySquashed`): migrate it with the old directory
first. The combined file can be undone only if each file could. A database first
migrated from it cannot use the directory it replaced. A shared (`once`) step
and an earlier squash are not squashed again.

## Running in production

The root `Dockerfile` builds an image with the server and `pg-gql`: no root, no
writable disk needed, `/healthz` as its health check.
[`deploy/kubernetes.yaml`](../deploy/kubernetes.yaml) runs two of them.
`test/operations/kubernetes_e2e.py` applies it to a cluster: a rollout and an
eviction lose no request, and a database outage restarts nothing.

Before the first request:

| | |
|---|---|
| Database role | Its own, without ownership of the tables or the right to change the schema. `pg-gql migrate` uses another |
| Connection | `PG_GQL_DB_HOST`, `_PORT`, `_NAME` and `_USER` all set, `verify-full` with the authority's certificate, the password in a passfile |
| Connections | Replicas during a rollout × `PG_GQL_POOL_SIZE`, plus migrations and operators, below `max_connections` |
| Sign-in | A provider ([Authentication](#authentication)). The admin secret is for operators, never in a client |
| TLS | Ended by the proxy in front; the server speaks plain HTTP |
| Management port | Reached by operators and Prometheus only |
| Limits | [Controls](#api-controls) for depth, rate and size, or registered operations alone |
| Watching | Scrape `/metrics`, load [`deploy/monitoring`](../deploy/monitoring), keep standard error: it is the audit record |
| Recovery | Backups of the database, restored once as a rehearsal. The server keeps nothing itself |

`/healthz` answers while the process is well, `/readyz` only while it can reach
a database it may serve. A server whose connections are all busy is still ready,
unless none has come back for five seconds. Restart on the first, route on the second. In
Kubernetes set `enableServiceLinks: false`: for a Service named `pg-gql` it
otherwise adds `PG_GQL_…` variables, and the server refuses names it does not
know.

## Releases, upgrades and restores

`scripts/package.sh <dir> <ssh-signing-key>` builds `pg-gql-<version>-<os>-<arch>.tar.gz`
with its checksum and signature; `scripts/verify-release.sh <dir>
<allowed-signers>` checks both before you unpack. The binaries use the host's
libpq and need its C library or a later one: build on the oldest system you
run. A tag `v<version>` makes the archives, for Linux and macOS, and the image
in CI, once the unit tests pass on macOS too, and leaves the release as a draft. `gh attestation verify <archive>
--repo <owner>/<repository>` shows which commit an archive came from.
`pg-gql version`, `GET /revision` and `pg_gql_build_info` say which
release runs.

- **Upgrade and go back.** Run `pg-gql setup` with the new release: it only adds
  to `pggql_control`, so the release before it still reads the database. A
  release that changes the record's form is refused by older ones
  (`UnsupportedRecord`).
- **Stop.** SIGTERM answers the requests in progress, then exits.
- **Restore.** `pg_dump -Fc` of the database includes the migration ledger,
  receipts, events and published revision. After `pg_restore` the same release
  serves the same revision; `pg-gql migrate` applies nothing twice.

## Failover

Point the server at a name that follows the primary. Requests fail within their
deadline while it is away, and a retry with the same `Idempotency-Key` finds
what had committed.

- Replicate synchronously if no acknowledged write may be lost.
- Stop the old primary. A running process refuses to open a connection on an
  older timeline, but that does not fence it for others
  ([0030](decisions/0030-failover-and-idle-connections.md)).
- `PG_GQL_DB_IDLE_SECONDS` returns the connections of a quiet tenant.

## Operator access

The [console](../console/README.md) signs people in at your provider. The admin
secret does everything. Give others only what they need on the
management listener:

| Scope | Allows |
|---|---|
| `metrics` | `GET /metrics` |
| `read` | `GET /revision`, `/inconsistencies`, `/operations`, `/openapi`, `/events`, `/audit`, `/schema`, `/capabilities` |
| `operate` | redelivering, invoking and pruning events |
| `deploy` | `POST /revision`, `/revision/check` |

A person sends a token from your identity provider, checked against
`PG_GQL_OPERATOR_JWT_ISSUER`, `PG_GQL_OPERATOR_JWT_AUDIENCE` and
`PG_GQL_OPERATOR_JWKS_URL` (or `PG_GQL_OPERATOR_JWT_HS256_KEY`; with neither, the
issuer's own keys are discovered), with scopes such
as `"scope": "pggql:read pggql:operate"`. A provider that cannot sign scopes, such
as Dex over a directory, lists groups instead: `PG_GQL_OPERATOR_GROUP_SCOPES`
(`readers=read,ops=operate,ops=deploy`) says what each group grants, from the
claim `PG_GQL_OPERATOR_GROUPS_CLAIM` (`groups`). A person is named in the audit by
`sub`, or by `PG_GQL_OPERATOR_NAME_CLAIM` (`email`) where the subject is opaque.
A service sends its own token, listed
by hash in `PG_GQL_OPERATORS_PATH`:

```json
{"operators": [{"name": "prometheus", "token_sha256": "<hex>",
                "scopes": ["metrics"], "expires_at": 1830000000}]}
```

Both are `Authorization: Bearer`. Every change is written to
`pggql_control.admin_audit` before it is made, and refused if it cannot be: the
server's database role needs `SELECT, INSERT, UPDATE` on that table
([0027](decisions/0027-operators-have-scopes-and-changes-a-record.md)).

## Behind PgBouncer

pg-gql pools connections itself, so one server needs no pooler. Many servers may,
and transaction mode works. PgBouncer 1.22 is tested:

```ini
pool_mode = transaction
ignore_startup_parameters = statement_timeout
max_prepared_statements = 200
```

- Without the second line PgBouncer refuses the connection, and the server's log says
  `pooler-refuses-a-setting`. PgBouncer then drops the timeout instead of setting it:
  set `statement_timeout` on the role. `PG_GQL_REQUEST_TIMEOUT_MS` still ends a
  request that takes too long.
- Before 1.20 PgBouncer cannot pass on `standard_conforming_strings`, which the SQL
  pg-gql writes is only safe with. It is on unless a role or database turns it off;
  the server refuses a connection where it is.
- Without the third repeated reads and writes are not prepared, and cost PostgreSQL more. Each
  connection notices that by itself; answers are the same.
- Run migrations and `pg-gql` commands against PostgreSQL itself: they hold a lock
  for a session.

## Read replicas and rotated secrets

With `PG_GQL_REPLICA_HOST` (and `PG_GQL_REPLICA_PORT`), queries read a streaming
replica while it has everything written `PG_GQL_REPLICA_MAX_LAG_MS` (5000) ago;
otherwise, and for writes, the primary. Send `x-pg-gql-consistency: primary`
where a request must see the latest writes. `PG_GQL_REPLICA_POOL_SIZE` bounds
its connections apart from the primary's, and `pg_gql_replica_usable` and
`pg_gql_replica_reads_total` report its use.

`PG_GQL_DB_PASSFILE`, used instead of `PG_GQL_DB_PASSWORD`, is a libpq password
file read for each new connection, as is `PG_GQL_DB_SSLROOTCERT`, so both rotate
without a restart
([0026](decisions/0026-queries-read-a-replica-that-keeps-up.md)).

To send some callers elsewhere, declare `routing` in the metadata. The first
rule that matches wins; anyone unmatched reads the replica, or the primary
without one:

```json
"routing": [{"role": "editor", "to": "primary"},
            {"session": {"x-hasura-region": "eu"}, "to": "eu"},
            {"headers": {"x-read-from": "reports"}, "to": "reports"},
            {"operation": "Report", "to": "reports"}]
```

A rule matches when everything it names does: the role, the session variables,
request headers (names in any case, values exactly) and the name of the
operation being run, which for a REST endpoint is its saved query's. Callers
choose their headers and operation names, so these only choose among standbys of
the one database, under the same permissions. A cached answer is kept per
destination.

A name such as `eu` is a further standby listed in
`PG_GQL_CONNECTIONS_PATH`:

```json
{"connections": {"eu": {"host": "db-eu", "port": 5432, "pool_size": 5,
                        "max_lag_ms": 5000}}}
```

## Cached answers

A query may ask for its answer to be kept, as in v2:

```graphql
query @cached(ttl: 120) { todo { id title } }
```

The same document, variables, role, session variables and tenant are answered
from memory for up to `ttl` seconds (1 to 300, default 60).
`refresh: true` reads afresh. Writes do not invalidate it; a new revision drops
it. Queries that reach a remote schema, answers with errors and REST endpoints
are not cached.

**Shared between servers**, optionally: attach a Redis or Valkey, and what one server
has answered the others need not ask the database for.

```sh
PG_GQL_REDIS_URL=rediss://user:password@cache.example.com:6380/0  # redis:// without TLS
PG_GQL_REDIS_KEY=$(openssl rand -hex 32)                         # the same on every server
```

Which queries are cached, and for whom, does not change. Everything stored is
encrypted with `PG_GQL_REDIS_KEY`, and what was altered is ignored. Use another key for
each environment. If the Redis is slow or gone, servers go on without it: a request
waits at most `PG_GQL_REDIS_TIMEOUT_MS` (25) for a command. Set `maxmemory` and
`maxmemory-policy allkeys-lru` on it. Metrics: `pg_gql_shared_cache_up`, `_hits_total`,
`_misses_total`, `_failures_total` and `_rejected_total`, which should stay 0
([0039](decisions/0039-a-shared-cache-is-optional.md)).

An authentication hook's answer is reused for the `max-age` of its
`Cache-Control`, at most an hour
([0025](decisions/0025-cached-answers.md)). Metrics count
`pg_gql_cache_hits_total`, `pg_gql_cache_misses_total` and
`pg_gql_auth_cache_hits_total`.

## REST endpoints over stored operations

Metadata may bind a method and path under `/api/v1/` to one GraphQL operation
with one root field:

```json
"endpoints": [
  {"name": "todo", "method": "GET", "path": "/api/v1/todo/{id}",
   "query": "query($id: Int!) { todo_by_pk(id: $id) { id title } }"},
  {"name": "finish", "method": "PUT", "path": "/api/v1/todo/{id}/done",
   "query": "mutation($id: Int!) { update_todo_by_pk(pk_columns: {id: $id}, _set: {done: true}) { id done } }"}]
```

Path segments and query-string values fill the variables of the same name; a
JSON body supplies the rest. A value may arrive once, and only for a declared
variable. The caller is authorized exactly as on `/v1/graphql`: a binding grants
nothing.

The answer is the root field's value, not wrapped in `data`. A null value is a
404, except that an insert whose conflict clause wrote nothing answers 204. A
failure is a `problem+json` document: a broken constraint is 409, a refused row
or role 403.

A query is always a `GET`, and a mutation never is. A `POST` write must send
`content-type: application/json`, with or without a body, so a page on another
site cannot send it unasked. A stored write keeps no receipt and refuses an
`Idempotency-Key`: a write that must be safe to retry is an application command.

Activation refuses a binding outside `/api/v1/`, a query that is not a `GET`, a
`GET` that writes, more than one root field, templates that overlap or name one
path's parameter two ways, a variable the schema cannot accept, and an operation
no one may run. `pg-gql plan` lists changed routes with the roles that may call
each. An endpoint calls generated operations; application commands have their
own REST binding.

### Moving from Hasura REST endpoints

Nothing is served under `/api/rest/`. `pg-gql import` and `convert` move each
saved endpoint to `/api/v1/`, turn a read sent by `POST` into a `GET`, and list
every old call beside its new one in the report's `routes`, with the key each
client must now unwrap. An endpoint with two root fields, or a read whose
variables a URL cannot carry, blocks the import.

### Cutting over

There is one switch and no mode that serves both. Rehearse it on a copy first
(`test/cli/cutover_e2e.py` does, on a fixture):

1. Give v2 a database login of its own, if it does not have one.
2. Export metadata, `convert`, and keep the report's `semantic_hash`.
3. Just before the switch, export and convert again. A different hash means the
   source changed: review it and rehearse again.
4. Move the clients' calls as the report's `routes` and patched documents say.
5. Fence v2: `ALTER ROLE <login> NOLOGIN`, then `pg_terminate_backend` for its
   sessions. Stopping the process alone leaves a restart able to write.
6. `pg-gql setup` the database from `project/tenancy.json`, then start the
   server with `project/metadata.json`.

A client left behind gets 404 on the old paths and `PersistedQueryNotFound` for
a cached hash. A source with event triggers does not convert, so there is no
event to carry across. To go back, stop the new server before `ALTER ROLE
<login> LOGIN`: never let both write. A dump made with
`--exclude-schema=hdb_catalog` restores and serves with nothing of v2.

### What stops a conversion

`convert` writes nothing until every dependency is retired or served another way,
and names each: by its path in the export for metadata (an unsupported feature,
a second source, a remote relationship), and by file for client documents. A client directory with no documents is a missing client,
unless the clients are the saved REST calls. An unused query is reported as
`ignored`: without an allow list v2 serves no collection by itself.

## Cursor pages

`"pages": ["item"]` in the metadata gives a tracked table with a primary key a
second root, `item_page`, for every role that can read the table and its key:

```graphql
item_page(first: 20, after: $cursor, where: {grp: {_eq: "a"}}, order_by: [{score: desc}]) {
  items { id score }
  nextCursor
  previousCursor
}
```

`GET /api/v1/pages/item?first=20&after=...&where={...}&order_by=[...]&fields=id,score`
is the same page: `where` and `order_by` are the JSON of the GraphQL arguments,
values are coerced the same way, and each transport takes the other's cursors.
Without `fields` it returns the role's columns.

- Ask forwards with `first` and `after`, or backwards with `last` and `before`,
  1 to 1000 rows. Items are in the same order either way.
- `order_by` takes this table's columns, and [a distance or a rank](#extensions). The primary key is appended, so no two
  rows tie. `asc` puts nulls last and `desc` puts them first, as PostgreSQL does.
- A cursor is a position, not a snapshot. Deleting the row it came from leaves
  it valid; a row whose sort values change can be seen twice or not at all.
- It is signed and bound to the role, the session claims, the tenant, `where`
  and `order_by`. Anything else is `invalid_cursor`; an old one is
  `expired_cursor`. A request that is not a page is `invalid_page`.
- Signed is not encrypted: it carries the sort values of one row the caller was
  shown. An order whose values do not fit in 8 KiB is `invalid_page`.
- A role's row limit shortens a page. When the rows end exactly on it, the last
  cursor leads to an empty page.
- A role with an allow list has to list the document the REST page runs.

| Setting | Meaning |
|---|---|
| `PG_GQL_CURSOR_KEYS` | Required with `pages`. Comma separated, at least 32 bytes each. The first signs and all verify: to rotate, put the new key first and drop the old one after the lifetime. |
| `PG_GQL_CURSOR_TTL_SECONDS` | Cursor lifetime, default 86400. |

## Global IDs

```json
"global_ids": [{"table": "item", "type": "item"}]
```

The table's rows get a `globalId` field, its root `item_by_global_id(globalId:)`,
and `GET /api/v1/objects/<globalId>` reads any listed type (`?fields=` as for
pages). Both APIs, mutation results and pages give the same ID.

- The ID is `g1.` and base64url of `[type, tenant, key values]`. It is not
  encrypted or signed: it grants nothing, and every lookup is planned as
  `item_by_pk` for whoever asks. No row and a hidden row answer alike.
- `type` is what survives renames. Rename the table or a key column and keep
  it. To change it, list the old one under `aliases`; old IDs still resolve.
  Changing which columns form the key, or their order, changes every ID.
- An ID of another type, another tenant or another codec version is
  `invalid_global_id`.
- A role reads `globalId` when it reads the whole key. A composed role shows it
  on the rows where it shows the key. A table needs a primary key.
- It reads as a column, so it can be filtered and ordered by, without an index.

### Moving from Relay

There is no Relay mode: `/v1beta1/relay` and `/v1/relay` are not served. Add
`pages` and `global_ids` for the tables a client pages or refetches, then change
the client:

| Relay | Here |
|---|---|
| `node(id: $id) { ... on album { title } }`, `$id: ID!` | `album_by_global_id(globalId: $id) { title }`, `$id: String!` |
| `id` | `globalId` |
| `album_connection(first:, after:)` | `album_page(first:, after:)` |
| `edges { node { ... } }` | `items { ... }` |
| `pageInfo.endCursor` with `hasNextPage` | `nextCursor`, null on the last page |
| `pageInfo.startCursor` with `hasPreviousPage` | `previousCursor`, null on the first page |

There are no per-row cursors. Cached IDs and cursors do not resolve
(`invalid_global_id`, `invalid_cursor`): drop the client cache and start again.
`pg-gql convert` writes nothing while a client document asks for `node` or a
`_connection`, and names each one.

v2's Relay paging can leave out rows whose sort value is null. Pages here return
them, so a client sorted on a nullable column sees more rows than before.

## REST and Zig bindings

Set `Command.rest` to bind the same operation under `/api/v1/`. A query may
bind `GET`; a command `POST`, `PUT` or `DELETE`. Authorization, transaction,
limits and `x-request-id` are those of the GraphQL field.

| Part of the request | Rule |
|---|---|
| `{name}` in the path | The argument `name`. `/reservations/mine` wins over `/reservations/{id}` |
| Other arguments | The query string of a `GET`, else a JSON object. A `DELETE` may send none |
| Each argument | One place only. An unknown, repeated or encoded-`/` value is 400 or 422 |
| `Accept` | Must allow `application/json`, checked before anything runs: 406 |

A success returns the result object with `Rest.status`; `.no_content` sends no
body. `.created` with `Rest.location`, such as
`/api/v1/reservations/{reservation_id}`, sends `Location` filled from the result.
`HEAD` is the `GET` without a body. `OPTIONS` and 405 list what the path takes in
`Allow`. From an allowed origin, a browser can read `Location` and
`x-request-id`.

**Versions.** A `GET` binding with `.validator = true` answers with a strong
`ETag`, `Cache-Control: private, no-cache` and `Vary` on the identity headers.
`If-None-Match` gives 304, after the caller is authorized and the row read
again. Other answers are `no-store`.

`PUT` and `DELETE` require `If-Match`: without it, 428. The handler locks the
row and passes what the resource's `GET` answers, same fields in the same order,
to `ctx.precondition`; a stale or weak tag gives 412, so of two writers holding
one version one wins. A handler that does not call it cannot commit such a
request. `If-Match: *` accepts any version. GraphQL calls carry no
precondition: publish a versioned write with `.graphql = false` unless its
arguments carry their own version.

Errors are `application/problem+json` with `status`, a stable `code` and
`requestId`: 400, 401 with `WWW-Authenticate`, 403, 404, 406, 408, 409 for
`reject` or a reused key, 411, 412, 413, 415, 422, 428, 429, 500 and 503 with
`Retry-After`. `ctx.reject("not_found")` answers 404; use it for a missing row
and a hidden one alike. From Zig, `engine.call` runs an operation with a session
and an argument map.

`kind = .query` publishes a GraphQL query field and runs in a read-only
transaction, so it cannot write. Only queries may bind `GET`. A query document
cannot mix registered queries with collections. `graphql = false` on a command,
or on `server.Config`, leaves REST only. A command bound to neither fails
startup.

A command `POST` needs an `Idempotency-Key`: 1 to 255 visible ASCII
characters, new for each intent. A GraphQL mutation with one command may send
the same header. The receipt commits with the effect, under the tenant, the user
and the command, so:

- repeating the request on either transport returns the first result, after the
  caller is authorized again;
- a duplicate that arrives while the first runs waits for it, or answers 503
  `deadline_exceeded`;
- the key with other arguments answers 409 `idempotency_key_reused`;
- a refused or failed command leaves no receipt.

So after a lost response or `commit_unknown`, send the same request with the
same key. Receipts are kept for `PG_GQL_RECEIPT_TTL_SECONDS` (one day); after
that the command runs again. The database role needs
`GRANT SELECT, INSERT, UPDATE, DELETE ON pggql_control.receipt`, or the server
does not start. Receipts hold command results: grant that to no other role. A
database set up by an earlier release gets the table from `pg-gql setup`.

## OpenAPI and tooling

Stored operations are described with their variables and the shape their one root
field answers. An insert documents its 204.

The document for typed commands, these routes, cursor pages and global IDs is
on the management listener, never the public one. With `PG_GQL_ADMIN_SECRET`
set:

```bash
pg-gql route http://127.0.0.1:9000 route.json --expect <revision>
```

```bash
pg-gql openapi http://127.0.0.1:9000 --role user
```

```bash
pg-gql request http://127.0.0.1:8080 /api/v1/items/1 --role user --session '{"x-hasura-user-id":"1"}'
```

`route` adds or replaces one endpoint in the expected revision. The console's
REST page does the same. `GET /openapi[?role=r]` gives the same bytes to both,
`status` names the SHA-256 of the administrator's document, which is part of
the revision ID, and a role's document holds only what that role may see and
call.

### Changes within a version

Activation is refused with 422 `BreakingChange`, naming the operations, when a
client of the served document would no longer work: an operation or field
removed, a type changed, or a new required input. It is judged on the
administrator's view, so removing access from a role is never held back; review
that with `openapi --role r --against old.json`, which exits 2 and lists them.

To retire a stored operation, set `"sunset": "YYYY-MM-DD"`. It is marked deprecated
and may be removed after that date. A replacement takes a new path.
`--allow-breaking` on `apply` or `route` overrides the check, and `revert`
always does. Only `/api/v1/` exists; there is no `/api/v2/`. GraphQL is not
covered by this check. Typed commands have no sunset date.

## Tenants

Set `Config.tenancy`, or `PG_GQL_TENANCY_PATH` to a manifest, to require a
member of one tenant for every application request. JWT is required, and the
token needs `sub`. `x-hasura-tenant-id` in the signed Hasura claims selects a
membership; request headers never do for a caller who is signed in. The directory is asked before the request
is read or a connection is taken. Admin-secret callers are refused, as are
`/query` and `/mutation` on the management listener. A caller with no
credentials is refused too, unless the operator set `PG_GQL_UNAUTHORIZED_ROLE`:
then it is that role in the one tenant this server holds (or, where they
[share tables](#tenants-that-share-tables), a public one it names), and nothing it sends
(a role, a user, the admin secret, a bad token) widens that. Commands read
`Context.tenant`, and row policies can filter on the claim.

```json
{"project":"shop","isolation":"database","serves":"north",
 "tenants":[{"id":"north","target":"db-north","epoch":1}],
 "members":[{"issuer":"https://id.example","subject":"ann","tenant":"north","roles":["member"]}]}
```

An application with open sign-up names its own user table instead of listing
people. With a database per tenant only:

```json
"registered":{"issuer":"https://id.example","table":"public.user","column":"id","roles":["user"]}
```

A token from that issuer whose `sub` is in the column is a member of the served
tenant, in those roles only. The table is asked on every request, so a new row
counts at once and a deleted one stops at once. `members` still decides for
everyone it lists, so a suspension there holds. Startup fails if the server
cannot read the column. Keep the table out of reach of roles that could add rows
for someone else. A release from before this field refuses a manifest that has it:
drop it to go back to one. A host that pins sessions itself supplies a `Directory`; this
rule is the ready-made server's.

A server serves one tenant, the manifest's `serves`. To serve another tenant,
run another server, or another `server.Server`. Where [tenants share
tables](#tenants-that-share-tables), one server serves them all.

With a schema per tenant, the metadata names tables without a schema and each
tenant says where they are:

```json
{"project":"shop","isolation":"schema","serves":"north","contract":"<digest>",
 "tenants":[{"id":"north","target":"db","epoch":1,"schema":"north"},
            {"id":"south","target":"db","epoch":1,"schema":"south"}],
 "members":[{"issuer":"https://id.example","subject":"ann","tenant":"north","roles":["seller"]}]}
```

Every tenant publishes the same names. Check them all, and get the digest to
pin, with:

```bash
pg-gql tenants metadata.json catalog.json tenancy.json
```

With `contract` set, a server whose tenant differs in types, keys or
relationships does not start, and cannot activate metadata that changes the
contract.

Each tenant has an `epoch`. To move a tenant or replace its primary, raise it,
run `pg-gql setup`, then start the new server. Setup waits for writes under way;
after it, a server still at the old epoch writes nothing (`StalePlacement`).

### Isolation

A project chooses `database`, `schema` or `shared` once, even with one tenant,
and every database it uses is locked to that choice before first use:

```bash
pg-gql setup tenancy.json targets.json
pg-gql migrate tenancy.json targets.json migrations
```

`targets.json` says where each target is:
`{"db-north":{"host":"db","port":5432,"user":"migrator","database":"shop"}}`.
The password comes from `PGPASSWORD` or libpq's password file. Setup and
migration use a role that may create schemas; the server's role needs no DDL.

The lock is a row in `pggql_control.project` (project, model, target) that
refuses updates. Setup is safe to repeat and to run twice at once; anything that
disagrees with the lock is refused, and another model means a new project and
moving the data. A database superuser can still remove the lock. `migrate` sends
each `.sql` file, in name order, to every database (`database`, `shared`) or
every tenant's schema (`schema`, with `search_path` set to it), and records it
there with its checksum. It changes nothing unless every target agrees with the
lock and the files. Each file runs in one transaction; one that commits for
itself is reported and needs inspection. PostgreSQL 14 or later.

In a `schema` project each file runs once per tenant. One that changes what the
schemas share starts with the line `-- pg-gql: once`: it runs once in each
database, without the tenant's `search_path`, so it names schemas itself, and
every tenant records it. Its down file runs when the last tenant rolls it back.

The console's SQL page writes and applies migrations through `pg-gql sql
tenancy.json targets.json migrations`, run where the files are
([0031](decisions/0031-console-sql-runs-where-the-migrations-are.md)).

To keep a new or lagging tenant out until it has caught up, set `"release"` in
the tenant manifest to the newest migration the code needs. The server refuses a
tenant whose history lacks it (`TenantBehind`).

A migration waits 5 seconds for a lock and then fails whole, rather than holding
every later query behind it; a script may `SET LOCAL lock_timeout` itself. DDL
that PostgreSQL refuses inside a transaction, such as `CREATE INDEX
CONCURRENTLY`, is refused here too: run it by hand, outside the release.

```bash
pg-gql migrations tenancy.json targets.json migrations          # applied and pending; exit 2 unless current
pg-gql baseline tenancy.json targets.json migrations 0007_x.sql # adopt a populated database, running nothing
pg-gql rollback tenancy.json targets.json migrations 0007_x.sql # undo what came after, newest first; `none` undoes all
pg-gql seed tenancy.json targets.json seeds                     # each file once, whole or not at all
```

`baseline` needs an empty history. `rollback` needs a `<name>.down.sql` beside
each migration it undoes, and refuses before changing anything if one is
missing; a down file restores structure, not data a column held. Back up with
`pg_dump`: a restored database carries its lock and history, so the targets file
alone changes. Test the restore.

The server refuses to start on a database with no lock, when project, model or
target differ, or when a `schema` project runs without tenancy. A server started from a schema snapshot while the database is away
checks each connection before using it. The C library loads only a set-up
database, and binds tenants only in `database` projects. Zig hosts that use the engine without
`server.Server` call `engine.isolation.read` and `admit` themselves.

### Settings

Deployment comes from `PG_GQL_*` variables. The prefix is reserved: a name the
server does not know stops it, as do two sources for the same thing (tracked
tables and metadata, or `Config.tenancy` and `PG_GQL_TENANCY_PATH`). No setting
turns a check off.

An embedded host calls `engine.tenancy.pin` and sets
`project.model.requires_tenant`; C uses `pg_gql_require_tenancy`. A manifest is
read once at start; supply `engine.tenancy.Directory` for live membership.
Application routes are not covered: their handlers authenticate themselves.

### Tenants that share tables

One server for every tenant, and a column that says whose each row is:

```json
{"project":"shop","isolation":"shared",
 "shared":{"target":"db","epoch":1,"column":"tenant_id",
           "columns":{"organization":"id"},"global":["country"]},
 "registered":{"issuer":"https://id.example","table":"membership","column":"user_id",
               "tenant":"tenant_id","role":"role","roles":["member","manager"]}}
```

- `column` is the column's name in the database. `columns` names the tables that
  call it something else, and `global` those every tenant may read and none may
  write. A table outside `public` is written `schema.table`.
- `registered` is as above, with the column that names the member's tenant and,
  if there is one, the column that holds their role there. The table is asked on
  every request, so a new tenant needs no restart.
- `"signed":{"issuer":"…","roles":[…]}` takes the issuer's signed
  `x-hasura-tenant-id` as membership instead, until the token expires. `members`
  may list people by hand, and decides for everyone it lists.
- Somebody in several tenants says which with a token that carries
  `x-hasura-tenant-id`; without it they are refused.

Roles say nothing of tenants. The engine adds the tenant to every read, total,
relationship, rule, update and delete, and sets the column on insert. Nobody can
write it: it is left out of what a role may insert or update, even if granted.
Rate limits, cached answers, cursors and subscriptions are each tenant's own.

The server does not start on what it cannot hold to a tenant:

| Refusal | Do |
|---|---|
| `TableWithoutTenant`, `UnknownTenantTable` | Name the column in `columns`, or list the table in `global`; correct the name |
| `GlobalTableWritten` | Drop the write grant; change such tables with a migration |
| `TenantPreset` | Drop the preset of the tenant column |
| `TenantNativeQuery` | Track a view that has the tenant column |
| `FunctionWithoutSession` | Give the function a `session_argument` and filter by its `x-hasura-tenant-id` |
| `EventTriggerStale` | Generate the triggers with `--tenancy tenancy.json`, and migrate |
| `AnonymousRoleNeedsTenant` | Say which tenants are `public`, or unset `PG_GQL_UNAUTHORIZED_ROLE` |
| `PublicTenantsUnreadable` | Correct the table or column of `public`, or grant `SELECT` on it |

**Callers who are not signed in**, such as a shop's visitors, are served as
`PG_GQL_UNAUTHORIZED_ROLE` in the tenants you call public:

```json
"public":{"table":"open_shop","column":"id"}
```

They name one in the `x-hasura-tenant-id` header, or in the headers of a
subscription's first message. Where each tenant has a host name of its own, have
your proxy set it. The table is asked on every request, so a view chooses who is
public and a row removed closes that tenant at once. Any other name, or none, is
answered 403 `tenant_denied`. Anybody may name any public tenant, so give the role
only what everyone may see. The header chooses nothing for a caller who is signed
in ([0048](decisions/0048-public-tenants-are-named-by-the-visitor.md)).

**Events and asynchronous actions** go out under the name of their tenant, in
`x-pggql-tenant`. An event's is read from its row by the trigger, whoever wrote
it, so generate the triggers with the same declaration:

```bash
zig-out/bin/pg-gql event-triggers project/metadata.json catalog.json migrations 0002_events --tenancy tenancy.json
```

A row given to another tenant sends its new one's name, and an event of a
`global` table none. All tenants wait in one queue, oldest first and eight at a
time for each trigger, so a tenant that writes very many rows at once delays the
others' events. On the management listener `GET /events` takes `&tenant=`, `prune`
takes `"tenant"` to clear one away, and `invoke` must be given one
([0044](decisions/0044-shared-tenants-have-their-own-effects.md)).

Yours to look after, since the server cannot see it:

- **Your own SQL.** What a function returns as rows of a tracked table is held to
  the tenant. What it reads elsewhere, computed fields of one value and typed
  commands are not: filter them by the tenant.
- **Keys.** Put the tenant column in unique and foreign keys. Without it a
  conflict tells one tenant that another's value exists, and a cascade can delete
  another's rows. Relationships that leave it out are named in a warning at start.
- **Indexes.** Every read filters by the tenant, so start indexes with that column.
- **One tenant far larger than the rest.** PostgreSQL soon keeps one plan for a
  repeated statement, made for a tenant of average size. For a tenant 200 times
  that, one read in ten measured took 16 ms where a plan of its own takes 2.4. With
  tenants that uneven, run `ALTER ROLE <the server's> SET plan_cache_mode =
  force_custom_plan`. It costs each statement a planning, up to 0.6 ms there
  ([0047](decisions/0047-one-plan-for-tenants-of-all-sizes.md)).

Why it is built so: [0037](decisions/0037-tenants-may-share-tables.md).

### Rows a write reaches

A write reaches the rows the role reads, unless its grant says otherwise in the
same form as `predicate`: `update_filter` and `delete_filter` choose the rows an
update or delete may touch, and `insert_scope` what a new row must match. An
update with its own filter may leave a row outside the read scope; only its
checks bind the result. They cannot be combined with `owner`. What a mutation
returns is not filtered again, as in v2. An upsert checks each row it inserts
as an insert and each row it updates as an update; an update with no check of
its own answers to the insert's. Where the two differ, the table cannot be
partitioned.

A write marked `insert_backend_only`, `update_backend_only` or
`delete_backend_only` is offered only to a request that presents the admin
secret, names the role and sends `x-hasura-use-backend-only-permissions: true`.
`query_root_fields` limits the role's query roots to those listed among
`select`, `select_by_pk` and `select_aggregate`; relationships are unaffected.
`subscription_root_fields` does the same for [subscriptions](#subscriptions), on
its own and with `select_stream` too: leave it out for all, or give `[]` for none.

### Written-row checks

A grant's `insert_predicate` and `update_predicate`, in the same form as
`predicate`, must also hold for every row written. A write that breaks one
changes nothing.

### Input validation

A grant's `insert_validation`, `update_validation` and `delete_validation` name
a webhook that is asked before the write, as v2's `validate_input`:

```json
{"url": "https://checks.internal/item", "timeout_seconds": 5,
 "headers": [{"name": "x-key", "value_from_env": "CHECK_KEY"}],
 "forward_client_headers": false}
```

It receives `{"version": 1, "role", "session_variables", "data": {"input": [...]}}`
with the caller's own input, without presets. Rows inserted through a
relationship are also sent to their table's hook. `200` allows the write; `400`
with `{"message": ...}` refuses it with those words; anything else fails the
request. Hooks are asked in order, before the transaction and without holding a
database connection, so a hook cannot rely on the rows being unchanged by the
time of the write: keep invariants in the database. An upsert asks the insert
hook only, as v2 does.

The URL must be `https` or loopback. A missing `value_from_env` stops the load,
and names starting `PG` are refused. The admin secret is never forwarded.
Administrators without a role are not checked. A native command cannot write
through a grant that has a hook.

## Actions

An action is a typed query or mutation field that your HTTP handler answers:

```json
"action_types": [
  {"name": "OrderInput", "kind": "input", "fields": [{"name": "sku", "type": "String!"}]},
  {"name": "OrderResult", "kind": "object", "fields": [{"name": "id", "type": "Int!"}]}
],
"actions": [{
  "name": "place_order", "operation": "mutation",
  "arguments": [{"name": "order", "type": "OrderInput!"}], "output": "OrderResult",
  "url": "https://orders.internal/place", "roles": ["user"]
}]
```

`action_types` kinds are `input`, `object`, `enum` (with `values`) and `scalar`.
A `url` must be HTTPS or loopback. `headers`, `forward_client_headers` and
`value_from_env` work as for input validation. `timeout_seconds` defaults to 30,
at most 300, and never outlasts the request.

Only the operator and the listed roles see the field. An inherited role may call
what any parent may.

The handler receives v2's body: `action.name`, `input`, `session_variables` and
`request_query`. A 2xx answer must be JSON of the declared type. Undeclared
fields are dropped; a missing non-null field, or a value of the wrong type or
outside its enum, fails the request. v2 passes some wrong scalar and enum values
on to the client. A 4xx answer `{"message": …, "extensions": …}` reaches the
caller. Anything else is one opaque error, logged with the trace ID.

The handler runs outside any database transaction, so an operation that selects
an action can select only actions and `__typename`. Actions run in order and the
first failure ends the request; earlier calls are not undone. There is no
`Idempotency-Key` receipt, so a request with the header is refused.

A saved endpoint under `/api/v1/` may call an action. A handler's refusal is a
400 problem with code `action_refused`, its message as `detail` and its
`extensions`; any other failure is a 500 `action_failed`.

`pg-gql import` and `convert` read v2's actions and custom types. Stored results
in `hdb_catalog.hdb_action_log` are not copied. A
role that only calls actions is kept, with no table. These stop the conversion:
a transform beyond substitution, a relationship on a type nested in another, an
environment template as the handler URL, a custom list of ignored headers, and
actions across tenants.

### Asynchronous actions

`"kind": "asynchronous"` on a mutation action makes the mutation answer a `uuid`
at once. A query field of the same name takes that `id` and answers `id`,
`created_at`, `output` and `errors`; the last two are null until the handler has
answered. `errors` is `{code, error, path}`, as v2 stores it.

Only the role and session variables that made a call can read it, and the
operator. v2 lets any permitted caller read any ID.

Calls are kept in `pggql_control.action_call`. Run `pg-gql setup` again on an
existing database, and grant the server's role
`SELECT, INSERT, UPDATE ON pggql_control.action_call`, or it does not start.
What is sent to the handler, including forwarded client headers, is stored until
the call ends and then erased. Results are kept until you delete them.

With tenants, a call carries its schema and tenant: only that tenant's instance
sends or reads it, and only while setup places the tenant there at the
instance's epoch. A disabled tenant's calls wait, and removing a tenant ends its
unsent ones. Row security keeps a tenant's role to its own schema's calls.

Any instance delivers, eight calls at a time, with the call's ID as
`Idempotency-Key`. A call that fails or times out is not retried. A stop waits
ten seconds for calls in flight. If an instance dies while sending, or a stop
outlasts that wait, the call ends with `delivery outcome unknown` once its
lease lapses (`timeout_seconds` plus ten). Set `"idempotent": true` on an action
whose handler acts once per `Idempotency-Key`, and it is sent again instead.

### Transforms

`request_transform` changes the HTTP call and `response_transform` the answer.
They are v2's transforms, as far as substitution goes:

```json
"request_transform": {
  "method": "PUT",
  "url": "{{$base_url}}/orders/{{$body.input.id}}",
  "query_params": {"by": "{{$session_variables['x-hasura-user-id']}}"},
  "add_headers": {"x-order": "{{$body.input.id}}"},
  "remove_headers": ["content-type"],
  "body": "{\"order\": {{$body.input}}}"
},
"response_transform": "{\"id\": {{$body.data.id}}}"
```

`?.` reads a step that may be absent as null. A template reads `$body`, which is the payload above, `$session_variables` and
`$base_url`, the action's `url`. A lone `{{…}}` is its JSON value; inside a
string, a string is put in as it is and anything else as JSON. A path the data
does not have, and no `?.` marks, fails the call. Conditionals, loops and
functions are not read, and `form` (fields) or `remove_body` may stand in place of `body`. GET and
DELETE need `remove_body`.

A `url` starts with `{{$base_url}}` followed by a path, and each value put into
it is percent-encoded, so an argument cannot change the host or the path's
shape; an empty value, or one that would make a `.` or `..` segment, fails the
call. It holds no query: declared `query_params` are the whole query, and
without them the action URL's own stays. A parameter that is one null
substitution is left out. An added header whose value has a line break fails the
call. As in v2, `response_transform` also rewrites a refusal, so a template that
fits only the answer hides the handler's message.

### Relationships from an answer

An `object` type that an action answers itself, alone or in lists, may lead to
tables:

```json
{"name": "Placed", "kind": "object",
 "fields": [{"name": "buyer_id", "type": "Int"}],
 "relationships": [{"name": "buyer", "kind": "object", "target": "person",
                    "columns": [{"source": "buyer_id", "target": "id"}]}]}
```

`source` is a field of the type and `target` a column of the collection, which
is a table or view. An
`array` relationship takes the arguments a table's does, and has
`<name>_aggregate` where the role may aggregate. A role has the field only where
it may read the table, and its row filter and limit apply to each answer. It
need not be able to read the joining column, nor select the field that holds the
key. A null or absent key gives `null`, or an empty list; v2 answers `null` for
the list, against its own type. Each selected relationship field is one query
after the handler answers, outside the action's call.

### From an OpenAPI document

```sh
pg-gql openapi-actions service.yaml https://service.internal/v1 actions.json
```

writes `action_types` and `actions` for the operations of an OpenAPI 3 document,
JSON or YAML, or for those in `--operations a,b`. Merge the two lists into the
metadata. No role is granted and no credential written: add `roles`, and
`headers` with `value_from_env` where the service asks for one.

A `GET` is a query and everything else a mutation, named for its
`operationId`. Path, query and required header parameters become arguments, a
JSON request body the argument `body`, and the JSON of the first 200, 201, 202
or 2XX response the output. `int64` is the scalar `Int64`, and a schema GraphQL
cannot say (a union, a map) the scalar `JSON`. The answer is checked against the
types, so a required property the service leaves out fails the call.

The report lists what was left out: operations with no JSON response or a
required body that is not JSON, cookie parameters, optional headers, list
parameters, and properties that are not GraphQL names. The command exits 2 when
an operation it was asked for made no action. References outside the document
are not followed.

## Database events

```json
"event_triggers": [{"name": "order_changed", "table": "orders",
  "insert": {}, "update": {"columns": ["status"]}, "delete": {"payload": ["id"]}}]
```

Each listed operation records an event in `pggql_control.event`, in the
transaction that wrote the row: through this server, another program or `psql`.
A rolled back write records nothing, and neither does `TRUNCATE`.

An update fires when a listed column's value changes, or with no list when
anything in the row does. `payload` names the columns kept of the row; without
it the whole row is kept, under database column names.

The triggers are a migration. Generate it, review it and apply it like any
other, after `pg-gql setup`:

```bash
zig-out/bin/pg-gql event-triggers project/metadata.json catalog.json migrations 0002_events
zig-out/bin/pg-gql migrate tenancy.json targets.json migrations
```

When the declarations change, name the metadata they replace with
`--previous`, so that the undo script restores it. The server does not start a
project whose triggers are missing, disabled, edited or left over, and reports a
lost one as `breaking` drift while it runs.

### Delivering them

```json
{"name": "order_changed", "table": "orders", "insert": {},
 "url": "https://hooks.internal/orders", "headers": [{"name": "x-token", "value_from_env": "HOOK_TOKEN"}],
 "retries": 3, "retry_interval_seconds": 15, "timeout_seconds": 60, "manual": true}
```

With a `url`, each event is posted there with v2's body; `request_transform`
is read as for actions. Delivery is at least once, so treat one `id` as one
event ([0022](decisions/0022-events-are-delivered-at-least-once.md)). Without a
`url`, events wait in the table for whatever else reads it.

The runtime role needs:

```sql
GRANT SELECT, INSERT, UPDATE, DELETE ON pggql_control.event TO app;
GRANT SELECT, INSERT ON pggql_control.event_invocation TO app;
```

On the management listener, with the admin secret:

| Request | Does |
| --- | --- |
| `GET /events?trigger=&status=&tenant=&limit=` | Backlog by trigger and status, and recent events |
| `GET /events/<id>` | One event and its attempts |
| `POST /events/<id>/redeliver` | Sends it again, with a fresh set of retries |
| `POST /events/invoke` `{"trigger": ..., "payload": ...}` | Sends a payload of your own, for a `manual` trigger |
| `POST /events/prune` `{"older_than_seconds": 604800}` | Removes old delivered and failed events; `"status": ["pending"]` drops a backlog |

With tenants, run `pg-gql setup` after any change of tenants or epochs: an
instance sends only the events of the tenant the database places with it, and
every call it makes names that tenant in `x-pggql-tenant`
([0023](decisions/0023-effects-keep-their-tenant.md)).

A trigger's `retention_hours` removes its delivered and failed events once they
are that old; pending ones stay. The server looks every
`PG_GQL_EVENT_CLEANUP_SECONDS` (60). Without it, call `prune` from your
scheduler. Either way, watch
the backlog: a trigger with no `url` only grows.

## Remote schemas

`remote_schemas` puts another GraphQL service's root fields beside the tables:

```json
{"remote_schemas": [{
  "name": "pets",
  "url": "https://pets.internal/graphql",
  "sdl": "type Query { pet(id: ID!): Pet } type Pet { name: String }",
  "headers": [{"name": "x-api-key", "value_from_env": "PETS_KEY"}],
  "timeout_seconds": 10,
  "root_fields": {"prefix": "pets_"},
  "type_names": {"prefix": "Pets", "mapping": {"Pet": "Animal"}}
}]}
```

`sdl` is the service's schema as committed, and is what clients see. Write it,
and later check the live service against it, with

```sh
pg-gql remote-schema metadata.json pets --out pets.graphql
```

which exits 2 and lists what differs. Only what changed in `sdl` is published.

A root field or type name already published, by a table, a command, an action or
an earlier service, stops compilation; `root_fields` and `type_names` rename
with a `prefix`, `suffix` or `mapping`; `mutation_fields` renames mutations
unlike queries. `field_names` renames the fields of the service's other object
and interface types, by the type's own name
(`{"Pet": {"mapping": {"name": "called"}}}`); a type must name an interface's
fields as the interface does. Permissions and relationships still use the
service's own names. A `namespace` puts a service's root fields under one field of
that name, as v2's `root_fields_namespace` does. Scalars of one name are one
scalar, and two services, or a table and a service's enum or input type, may
declare the same type alike.

The fields an operation takes from one service go to it as one document, their
argument values as variables. Its errors come back with their paths, beside what
the database answered; no answer, a late one, a redirect or a status other than
2xx fails that service's fields only, with code `remote-schema-error`. A mutation
may select the fields of one service and nothing else. `https` or loopback only;
a service gets the declared headers, the session variables, and the caller's own
headers only with `forward_client_headers`, without any `x-hasura-*` one: what
is not in the session is not said for it. Each selection of a namespace is a
document of its own.

The operator has all of a service. A role has what `roles` gives it, as part of
`sdl` in the service's own names, and nothing without an entry; an inherited role
needs its own, which [the importer](importing.md) writes as v2 would give it.

```json
"roles": [{"role": "user", "sdl":
  "type Query { pet(id: ID!, owner: ID @preset(value: \"x-hasura-user-id\")): Pet } type Pet { name: String }"}]
```

`@preset(value: ...)` takes an argument out of the role's schema and fills it:
a session variable where the string starts `x-hasura-`, unless `static: true`,
and otherwise the value as written. A request without the variable is refused.
A permission may only leave things out, and not a required argument or input
field. An interface's field and its implementers' must be preset alike, since
either way of selecting it must fill the same values.

A preset on an input object's field works as v2's does. The field leaves the
role's schema and is put into every object of that type the call sends, at any
depth; an argument the caller leaves out stays out. Where every field of a type
is preset, arguments of that type leave the schema too and are always sent. A
list of such a type is refused.

A service's own subscriptions are not published.

### A service's field on a table

```json
"remote_relationships": [{"source": "todo", "name": "owner", "remote_schema": "people",
  "field": {"user_by_pk": {"arguments": {"id": "$owner_id"}}}}]
```

`todo { owner { name } }` then answers the service's field for each row. `field`
is the path of the service's fields, in its own names, as v2's `remote_field`;
`"$column"` is that column of the row. Arguments the declaration does not bind
stay the caller's, and input objects it binds in part are merged.

The service gets one document with each distinct key once, after the rows are
read and with no database connection held. A row with a null key is not asked
about. `max_keys`, 1000 unless set, limits the distinct keys of one field; past
it the field is an error and nothing is sent.

A role needs no grant on a bound column: the value goes to the service and not
to the caller, and row filters still choose the rows. It does need the service's
field, with every bound argument, in its `sdl`; a preset on a bound argument
removes the join for that role.

The joined field is always nullable. When the service fails, only that field is
lost, with an error at the row's path. After a mutation the error says the write
was committed and carries `extensions.committed`; a REST endpoint answers
`committed_remote_schema_error`. Do not retry such a write.

Not yet: joins from a service's type, and joins beneath an action.

## Apollo Federation

`entities` makes pg-gql a subgraph. Each listed table needs a primary key:

```json
{"entities": ["author", "line"]}
```

`_service { sdl }` answers the caller's own schema with `@key` on each entity,
and is refused where introspection is disabled. `_entities(representations:)`
reads each named row as `<table>_by_pk` would for the caller, so a row it may
not see is `null`. A role has an entity only where it can read every column of
the key. Representations count against a role's node limit as aliases would.
Compose from the schema of a role that may read what the graph is to offer.

## Telemetry

Every request has a trace id: the caller's `traceparent`, or a new one. The
response returns it as `x-request-id`, and each statement ends with
`/*trace_id='…'*/`, so PostgreSQL's logs and activity views name the request.
Not one that repeats: PostgreSQL keeps those prepared, under one text for all
who ask. The `sql` span below still has its time.

**Prepared statements.** A connection prepares a read or a write the second time it sees it, up to
64 of them, and again every minute, so that a changed column is not read by its old
type for longer (see [decision 0043](decisions/0043-repeated-writes-are-prepared.md) before
changing a `timestamp` to a `timestamptz`). PostgreSQL picks between a plan for the values given and one for any value; if
it picks badly for tenants of very different sizes, set `plan_cache_mode` to
`force_custom_plan` on the server's role.

**Traces.** `PG_GQL_OTLP_ENDPOINT` is a collector's full traces URL (HTTPS, or
loopback HTTP), sent OTLP/HTTP JSON. A request is a server span, child of the
caller's, with `authenticate`, `plan` (reading, validating, permissions and SQL),
`pool_wait`, `sql` and `respond` under it. `sql` names the kind of statement,
never its text. A request keeps 16 stages and counts the rest in
`pg_gql.spans_dropped`. `PG_GQL_TRACE_SAMPLE` (1) is the share of requests that
went well whose traces are sent, chosen by trace id so replicas agree. Failed
requests, errors inside a 200 among them, are all sent.

**Metrics** are served at `/metrics` on the management listener only:
`PG_GQL_MANAGEMENT_PORT`, without a secret on loopback and with the admin secret
elsewhere. Latency, response and error counts by route class, database errors by
SQLSTATE class, statement and pool-wait latency, and pool and connection gauges.
Each event trigger has `pg_gql_events` by status and `pg_gql_event_lag_seconds`,
the wait of its oldest unsent event; `pg_gql_event_backlog_readable` is 0 when a
scrape could not read them. No label comes from a request.
[`deploy/monitoring`](../deploy/monitoring) holds Prometheus alert rules and a
Grafana dashboard over these. The rules scrape job `pg-gql`; the event alerts
clear once the events are delivered or pruned (`POST /events/prune`).

**Audit.** Each write, each request answered with errors and each refusal
(401, 403, 429, 5xx) logs one `audit {…}` line: trace id, route, registered
operation, role, `x-hasura-user-id`, tenant, whether it wrote, status, error
count, SQLSTATE and duration. The serving thread writes it, so it is not dropped
like an event. It goes to standard error: collect and retain it there. It records
attempts; `errors` 0 with status 200 means the write committed.

**Events.** `server.Config.observer` receives the same data per request, without
role, user or tenant. `exportFn` runs on its own thread and must return within a
bounded time. A slow or failing exporter or collector never delays a request: the
buffer (`PG_GQL_TELEMETRY_QUEUE`, 1024) drops events, counted by
`pg_gql_telemetry_events_dropped_total` and
`pg_gql_telemetry_export_failures_total`.

**OTLP metrics and logs.** `PG_GQL_OTLP_METRICS_ENDPOINT` and
`PG_GQL_OTLP_LOGS_ENDPOINT` are full URLs, held to the same rule as traces.
Metrics are what `/metrics` answers, under the same names, as cumulative sums,
gauges and histograms every `PG_GQL_OTLP_METRICS_SECONDS` (60) and once on
stopping. Logs are the lines written to standard error, the audit record with
its role, user and tenant among them, sent each second; up to
`PG_GQL_TELEMETRY_QUEUE` wait, a longer line is cut at 2048 bytes, and what is
lost is counted as dropped. Standard error keeps every line, so collect that
where nothing may be lost. A failed send is counted, not logged.
`PG_GQL_OTLP_HEADERS`, a JSON list of `{"name", "value"}`, is sent with all
three. An application that embeds the server exports logs by setting
`std_options.logFn` to the server's `logFn`.

## Routes and services

`server.Config.routes` mounts handlers on the public listener. They get the
method, target, headers and a body of at most 64 KiB. The engine does not
authenticate them: the handler must, for example by checking a webhook
signature. Engine paths and `/v1`, `/v2` and `/api/v1` are reserved, and a
reserved or duplicate route fails startup.

`server.Config.services` start in order before the server listens and stop in
reverse after it has drained. A failed start stops what had started. Pass a
service to a command through `Command.state` or to a route through
`Route.context`, and pass a substitute there in tests.

`server.run` serves until SIGTERM or SIGINT, finishes the requests in progress and
stops; a second signal ends the process. A host that needs more uses
`server.Server`: `start`, then `stop`, which stops admitting, finishes the
requests in progress and releases everything. Servers share no state, so one
process may run several, each with its own `Config.environment`.

## Not yet provided

Non-scalar arguments. The server applies no migrations: a release runs
`pg-gql migrate` with a role that may change the schema, then starts the server with one that may not.

## Activating metadata

With `PG_GQL_METADATA_FILE`, a management listener and an admin secret, new
metadata replaces the old without a restart. Read the active revision:

```bash
curl -H "x-hasura-admin-secret: $PG_GQL_ADMIN_SECRET" http://127.0.0.1:$PG_GQL_MANAGEMENT_PORT/revision
```

Browsers are refused here, but for the [console](../console/README.md). With
`PG_GQL_CONSOLE_DIR` the listener serves it at `/console/` and answers its page,
under a name for your own machine only: reach a remote server's through a
tunnel. For one served elsewhere, name its origin in `PG_GQL_CONSOLE_ORIGIN`;
the listener must then be on loopback. Either way it sends the admin secret or
an operator's token.

`POST /revision` with `{"expected": "<revision>", "metadata": {...}}` compiles
the metadata against the database as it is now. It activates it only if
`expected` still names the active revision.

| Answer | Meaning |
|---|---|
| 200 | Active for new requests, and written to the metadata file |
| 409 `RevisionConflict` | Someone else published first; review again |
| 409 `RevisionDraining` | Requests still run under an earlier revision |
| 422 | The candidate is invalid, or `BreakingChange` ([above](#changes-within-a-version)); nothing changed |

### Changing a part

`POST /revision` also takes `changes` in place of `metadata`, made in order, all
or none:

```json
{"expected": "<revision>", "changes": [
  {"set": ["tables", "task"]},
  {"set": ["roles", "viewer", "select", "task"], "value": {"collection": "task", "columns": ["id"]}},
  {"set": ["roles", "viewer", "select", "note", "limit"], "value": 50},
  {"remove": ["relationships", "task.owner"]}]}
```

A path goes down by key, and in a list by the member's name. A relationship or
computed field is named `source.name`, a grant by its `collection`. `set` replaces
the whole part it names, or adds it. A member of a list of names needs no `value`.
What would be left dangling is refused, so remove a table together with the grants
that read it.

`POST /revision/check` takes the same body, whole metadata or changes. It answers
with the revision that would follow, the `roles` that would differ and the
operations that would break (`breaking`), and activates nothing.

422 `UnknownPath`, `InvalidChange` and `AmbiguousPath` name the `change` at fault,
counted from 0 ([0035](decisions/0035-metadata-changes-by-name.md)).

### While a revision takes over

A request finishes under the revision it started with. Wait for
`"draining": false` before treating a revoked permission as gone. `drift` is
`none`, `additive` or `breaking`, and is computed when you ask. It does not
affect readiness.

### Several replicas

Set `PG_GQL_SYNC_SECONDS` (1–60) on each, and one activation reaches all: it is
recorded in `pggql_control.published` and the others take it up within that many
seconds. One that cannot serve it keeps what it had and answers 503 on
`/readyz`; a new one does not start. This needs `pg-gql setup` and `SELECT,
INSERT, UPDATE` on that table
([0029](decisions/0029-replicas-follow-the-published-revision.md)). Without it
each replica is activated separately.

### From the command line

`pg-gql` reviews a change offline, from metadata and a catalog snapshot:

```bash
pg-gql describe metadata.json catalog.json --role user --limit 20
```

```bash
pg-gql plan current.json candidate.json catalog.json
```

```bash
pg-gql test candidate.json catalog.json cases.json
```

A case is `{"name", "role", "session", "query", "expect": "allowed" | "denied"}`;
it is planned, not executed. Against the management listener, with
`PG_GQL_ADMIN_SECRET` set:

```bash
pg-gql apply http://127.0.0.1:9000 candidate.json --expect <revision>
```

One part at a time, with a list of changes in a file:

```bash
pg-gql show http://127.0.0.1:9000 roles viewer select task
```

```bash
pg-gql change http://127.0.0.1:9000 changes.json --expect <revision> --check
```

Without `--check` it is activated. `pg-gql edit metadata.json changes.json` makes the
same changes to a file and prints the result, for metadata kept in a repository.

`status`, `export <url> [revision]` and `revert <url> <revision> --expect
<current>` complete the set. Repeating an apply that already happened succeeds.
Activated revisions are kept in `<metadata file>.revisions/`; keep that with the
file. Revert compiles the old metadata against today's database, so it can be
refused. Plain HTTP is accepted only to the loopback host.

## Coming from Hasura v2

[Import the metadata](importing.md). [What is not provided](standard.md).

## Promoting a release

One build moves from environment to environment; only `PG_GQL_*` settings and
the database differ.

1. Where it was tested, read `contract` from `GET /revision` on the management
   listener. It covers role schemas and policies, command signatures, REST
   bindings and persisted documents, not handler bodies.
2. Make the next database with `pg-gql setup` and `pg-gql migrate`.
   `pg-gql migrations` exits 2 while one is pending.
3. Start the same binary with `PG_GQL_CONTRACT` set to that digest.

A build or database that gives another contract does not start
(`IncompatibleContract`), and metadata that would change it cannot be
activated. So an old binary, a handler with a new signature, or an altered
table stops at startup, not at a client. Idempotency receipts live in the
database, so a request replayed across the restart still commits once.

## Gaps against the ownership contract

Reviewed against [the foundation contract](production/foundation.md). The layout
and boundary hold. These parts of the contract are not met:

| Contract | Today | Gate |
|---|---|---|
| Fixtures live in the app | Seed data is in `dev/`; the example's database test is still in the engine's `test/app/` | Open |
| Deploy and roll back an app with its bundle | A contract pin refuses the wrong build, the archive carries `release.json`, and going back to an earlier build is rehearsed; the archive is not versioned with an app's bundle | G3 |
