# Importing Hasura v2 metadata

The importer converts one project, once. It either writes metadata that the
engine accepts, or it writes nothing and names every path that stopped it.

```bash
zig build
```

Write the catalog of the target database (the server exits after writing it):

```bash
PG_GQL_EXPORT_SCHEMA_FILE=catalog.json zig-out/bin/pg-gql-server
```

The export holds no table rows, except for enum tables: name any table marked
`is_enum` in `PG_GQL_EXPORT_ENUM_TABLES` (comma separated). Name the tracked
functions and computed-field functions in `PG_GQL_EXPORT_FUNCTIONS` the same way.

Convert a metadata directory or an exported `.json` file:

```bash
zig-out/bin/pg-gql import hasura/metadata catalog.json metadata.json > report.json
```

Then set the database up once ([Isolation](guides/migrations.md#isolation)) and
serve with `PG_GQL_METADATA_FILE=metadata.json`.

| Exit | Meaning |
|---|---|
| 0 | `metadata.json` was written |
| 2 | Something is blocked; nothing was written |
| 1 | The input could not be read |

The report marks each path `converted`, `ignored` (with the reason) or
`blocked`, and lists the environment variables the source reads. The importer
never reads them and never copies a connection string.

## Standalone project

`convert` writes a project that no longer needs the export:

```bash
pg-gql convert hasura/metadata catalog.json out --project shop \
  --isolation database --clients client-documents > report.json
```

| Output | What it is |
|---|---|
| `project/metadata.json` | The grants, relationships and endpoints |
| `project/tenancy.json` | The project's [isolation](guides/migrations.md#isolation) |
| `clients/` | Your documents, with names moved to the converted project's |
| `report.json` | Every converted path, every rename, and the semantic hash |

`--clients` holds every GraphQL document your clients send, as `.graphql` or
`.gql` files. For a [schema per tenant](#per-tenant-names), pass
`--isolation schema --names names.json` and one directory per tenant.
`--isolation shared` writes a `tenancy.json` to finish: say which column holds the
tenant and who is in one ([tenants that share tables](guides/tenancy.md#tenants-that-share-tables)).

Nothing is written, and the exit code is 2, when anything is blocked, a client
directory is missing, a file is not a document, or a root field or type does not
exist in the converted project. The output directory must be empty.

Renaming a root field renames its key in the response, and a type prefix changes
`__typename`. The report lists each rename for the code that reads responses.
Only root fields and type names are checked, against the whole project rather
than one role, so replay the clients' operations before cutover.

The semantic hash is the bundle digest, or the shared client contract for
tenants. It does not depend on the order of the declarations.

## Per-tenant names

A project that gives each schema-per-tenant tenant its own root names, roles or
type names converts with a name map:

```bash
pg-gql import metadata catalog.json native.json --names names.json
```

```json
{"tenants": [
  {"id": "north", "source": "default", "schema": "north",
   "roles": {"north_seller": "seller"}, "collections": {"northLine": "order_line"}},
  {"id": "south", "source": "south_source", "schema": "south",
   "roles": {"south_seller": "seller"}}
]}
```

A collection is named for its table unless `collections` says otherwise. Root
namespaces and prefixes are dropped. Each tenant is converted on its own and all
must come out identical, against identical tables; any difference blocks. The
result works with a [schema per tenant](guides/tenancy.md). Clients move
to the new names. REST endpoints and inherited roles must be rewritten for them.

## Comparing deployments

```bash
zig-out/bin/pg-gql bundle metadata.json catalog.json
```

The manifest holds digests of the tracked catalog, each role's schema and
rules, and each command's contract. The server logs the same `bundle` digest
at startup. It ignores map order, database OIDs, connections and secrets, so
equal digests mean the two serve the same contract. The CLI has no
application modules: to include commands, call `engine.bundle.manifest` from
the application.

Numeric values answer as strings, keeping their precision, where v2 answers
JSON numbers. The report names every readable `numeric` column: a client that
compares or sorts one must convert it first, since text order and text
comparison give no error, only a wrong order. One that asks `rating ? … : …` must
convert it too: `"0"` counts as true. So do the sum of a `bigint` column and the statistics of a
`numeric` one, which are typed `numeric`. A `count` filter on related rows honours `distinct` and several
`arguments`; v2 ignores the first and fails on the second.

Where this engine is stricter than v2, or answers what v2 cannot:

- An object relationship is nullable for a role, whose row filter may hide it.
- An inherited role whose parents read different rows returns from a write only
  the columns its writing parents show, and offers no computed field that needs
  the whole row.
- Ordering by a related aggregate needs `allow_aggregates` on the target.
- `update_many` answers one entry per update, also for one that sets nothing.
  v2 answers none when all set nothing and fails when only some do.
- `update_<t>_by_pk` with nothing to set answers `null`; v2 answers `{}`.
- A variable declared `[T!]` refuses a null element; v2 lets it through.
- `_in` on `jsonb` and array columns, and `jsonb[]` filters and writes, work
  here; v2 fails with a database error.
- A row that a check finds neither true nor false, because a column it compares is
  null, is refused; v2 writes it, as a `CHECK` constraint does. The report names each such
  check and its columns. To allow them, add `{"score": {"_is_null": true}}` by `_or`.

## Converted

- One PostgreSQL source and its tables, with `custom_name`, enum tables,
  custom column names and custom root fields.
- Object and array relationships, from foreign keys or manual mappings.
- Select permissions: listed columns, row filters, limits, aggregations.
- Filters and checks: every operator v2 has for the column's type, with a value, an
  `X-Hasura-*` variable or, by `_ceq` and the like, another column; `_and`, `_or`, `_not`,
  relationships and `_exists`. [Each of them](../test/permission/rule_compare.py) is
  compared with v2, for 40 column types.
- Insert, update and delete permissions, each with its own rows, checks and column
  presets, also for a role that cannot read the table.
- Tracked functions with their exposure, session argument and mutation
  permissions; computed fields and their grants; native queries and the logical
  models they return. See [functions](guides/schema.md#functions) for where
  these differ from v2.
- REST endpoints and the queries they name, one binding per method. They answer
  the same data as v2; failures are `problem+json` documents, and a role that
  may not call one gets 403. A query no endpoint names is dropped.

- Actions and their custom types
  ([actions](guides/actions.md)).
- Apollo Federation tables (`apollo_federation_config`), as
  [entities](guides/remote-schemas.md#apollo-federation). Unlike v2, a role that cannot
  read a table's whole key does not have it as one.
- Remote schemas, their role permissions, namespaces, type names and renamed
  query and mutation fields. An export does not hold a service's schema, so
  fetch each one first, review and commit it, then name the directory:

  ```bash
  zig-out/bin/pg-gql remote-sdls hasura/metadata sdl
  zig-out/bin/pg-gql import hasura/metadata catalog.json metadata.json --remote-sdls sdl > report.json
  ```

  A table's remote relationship to one of them converts to
  [a join](guides/remote-schemas.md#a-services-field-on-a-table). Three differences from
  v2: a role whose permission presets a bound argument does not have the field;
  a failing service costs that field, not the response; and a missing row inside
  a nested path is null, not an error.
  An inherited role has a service's fields where those of its parents which have
  any are written alike, as v2 gives them. Where they are not, it has none of
  that service and the report says so.

- Event triggers, with their operations, columns, payloads, retries, headers,
  request transforms and manual flag, as
  [database events](guides/events.md). Generate their triggers
  with `pg-gql event-triggers` and migrate before starting. v2's own triggers
  stay in the database it managed: drop them when you cut over, or both record.

## Blocked

Rewrite these in the source, or move the operation into a
[command](guides/custom-applications.md#commands).

| Source | Why |
|---|---|
| A rule that v2 itself calls inconsistent, or that no request of it could satisfy, such as `"seven"` for an integer | It is named, with the reason, here and not at the first request |
| A rule that compares with `null` beneath a `_not`, in a check, or on a column that is never null | v2 decides nothing by it, though it reads as if it did. Say `_is_null` |
| A session variable as the whole list of `_in` or `_nin`, on an array, `geometry` or `geography` column | It cannot hold such a list. Name one variable for each |
| A rule that reads `X-Hasura-Role` | A role's rules are its own already |
| An insert or update whose every column is preset | GraphQL has no input object without a field |
| `columns: "*"` | New database columns would be granted |
| Row limit with aggregations, or of zero | v2 counts every row; the engine counts limited rows |
| SQL migrations | `pg-gql convert-migrations <migrations/database> <out>` writes `<version>_<name>.sql` and `.down.sql`, padding versions so name order is version order. It writes nothing for a directory it cannot read whole, and warns where SQL names Hasura's own schemas. On a database v2 had migrated, [`baseline`](guides/README.md) the newest version `hasura migrate status` shows as applied, which may be older than the newest file. Squash before converting |
| Allow lists, introspection settings | Converted, and enforced. v2 enforces an allow list only with `HASURA_GRAPHQL_ENABLE_ALLOWLIST`: if that is off, remove `allowlist` from the metadata first, or callers are refused. The import warns of it |
| Cron triggers | Not supported |
| API limits: depth, node, time, batch, rate | `limits`. `depth` is v2's plus one, since the fields count as a level here; `node_limit` is `objects`; a time limit cannot exceed the server's request timeout; a batch never holds more than 10; rate counts fixed minutes, and `unique_params` is `rate_key`. With `IP` behind a proxy, set `PG_GQL_CLIENT_IP_HEADER` |
| An event trigger's `webhook_from_env` or templated URL | State the URL |
| An event trigger's `cleanup_config`, unless paused | `retention_hours`, from `clear_older_than` (168 if unset). Events go as they reach that age rather than on a schedule, with their attempts |
| An event trigger's `response_transform` | Not supported |
| A remote schema's `url_from_env` or templated URL | State the URL |
| A remote relationship from a table to a table of the same source (`to_source`) | A relationship by column mapping, which also filters, orders and nests inserts. To many over a nullable column is blocked: v2 answers `null` where it is null, a relationship `[]` |
| Remote relationships from a remote type, or to another database | Not supported |
| A logical model's row limit, native query relationships, function or computed-field `custom_name` | Not supported |
| Unknown keys and unreferenced files | Never guessed |

## Filter values

As in v2, `null`, or a variable with no value, inside `where` is an error rather
than a condition that disappears. An omitted `where` or `limit` variable means
none.

## Not in metadata

Set these on the server: the database connection, the admin secret, JWT, CORS
and the anonymous role (`PG_GQL_UNAUTHORIZED_ROLE`).

**Tokens change.** Whatever signs them must add `iss` and `aud`, matching
`PG_GQL_JWT_ISSUER` and `PG_GQL_JWT_AUDIENCE`, and, for a converted project,
`sub`. The Hasura claims stay as they are: a `HASURA_GRAPHQL_JWT_SECRET`
with `claims_namespace`, `claims_namespace_path`, `claims_format` or
`claims_map` becomes [`PG_GQL_JWT_CLAIMS`](guides/README.md), and
`HASURA_GRAPHQL_JWT_SECRETS` becomes `PG_GQL_JWT_PROVIDERS`. Its `header` and
`allowed_skew` carry over; a cookie client must send an allowed `Origin` to
write. A token without them, or without an `exp`, is refused, so
tokens signed before the cutover stop working. An application with open sign-up
also names its user table as the member list
([Tenants](guides/tenancy.md)).

Clients that relied on these need a change:

| Request | v2 | Here |
|---|---|---|
| A number or truth value as text in a variable | Accepted, `" 1"`, `"0x1"` and `"t"` too | Accepted in its plain spelling, `"1"` or `"true"` |
| Text for a number written in the document, `id: "1"` | Accepted | Refused when sent, as any GraphQL checker does |
| A body over 1 MiB, or with over 65,535 values | Accepted | 413: raise `PG_GQL_MAX_REQUEST_BYTES`, or send it in parts |
| A fragment on another type | Ignored | Refused |
| A variable the operation does not declare | Refused | Ignored |
| Object relationship type | Non-null when the key is | Nullable, since a row filter can hide the target |
| A failed sign-in | 200 with an error | The same error and code, with a 401, 403 or 503 |
| A database error that is not about a constraint or a value of the request | PostgreSQL's words | Its SQLSTATE: the words can quote [a row the caller may not see](decisions/0049-refusals-say-what-and-where.md) |
| `@cached` | Any `ttl` | A `ttl` of 1 to 300 seconds |
| The older `graphql-ws` WebSocket subprotocol | Accepted | Refused: use `graphql-transport-ws` |

A converted project does not promise identical responses. Errors have v2's message, path
and code, but [some requests are refused by one and not the
other](../test/query/error_compare.py), and [other known
differences](../test/replay/expected.json) remain. Replay your client's operations before
cutover.

## Moving from Hasura REST endpoints

Nothing is served under `/api/rest/`. `pg-gql import` and `convert` move each
saved endpoint to `/api/v1/`, turn a read sent by `POST` into a `GET`, and list
every old call beside its new one in the report's `routes`, with the key each
client must now unwrap. An endpoint with two root fields, or a read whose
variables a URL cannot carry, blocks the import.

## Cutting over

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

## What stops a conversion

`convert` writes nothing until every dependency is retired or served another way,
and names each: by its path in the export for metadata (an unsupported feature,
a second source, a remote relationship), and by file for client documents. A client directory with no documents is a missing client,
unless the clients are the saved REST calls. An unused query is reported as
`ignored`: without an allow list v2 serves no collection by itself.
