# Using one part on its own

Each part is a named Zig module of this package. Import only what you need: a
module you do not import is not built, and only `pg_wire` and what imports it needs
libpq.

```zig
// build.zig
const pg_gql = b.dependency("pg_gql", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("jwt", pg_gql.module("jwt"));
```

[`test/zig-consumer/modules.zig`](../test/zig-consumer/modules.zig) is a signed-in
GraphQL endpoint made of the general modules, with no database. CI runs it from a
package of its own.

## General: nothing of this project in them

| Module | Gives | Imports |
|---|---|---|
| `graphql` | GraphQL text to a syntax tree, and to one operation ready to run: variables, fragments, `@skip` and `@include`. No schema | `json`, `refusal` |
| `graphql_types` | A GraphQL schema from any source: read and write SDL, answer `__schema`, check what a request sends | `graphql`, `json` |
| `json` | Reads and writes JSON: numbers keep every digit, and no nesting ends the process | |
| `refusal` | What is wrong and where: a message, a path and a code | |
| `jwt` | Verifies a token's signature, issuer, audience and times, by a shared key or a JWK set that refreshes | `http_client`, `json` |
| `http_client` | One HTTP call, bounded in time and size | `http_transport` |
| `http_transport` | What `std.http.Server` lacks: clients and services that are slow without holding up the others, deadlines on reads and writes, strict request heads | libc |
| `pg_wire` | PostgreSQL through libpq: connections, parameters, a pool, cancel | libpq |

## The engine's

All but `ndc_ir`, `query_builder`, `graphql_parser` and `events` import `json` too.

| Module | Gives | Imports |
|---|---|---|
| `ndc_ir` | A query or mutation as data | |
| `schema` | Tables, types and relationships as data; project metadata | `ndc_ir`, `refusal` |
| `sql_gen` | A query as SQL and parameters. No I/O | `ndc_ir`, `schema` |
| `query_builder` | Queries written in Zig | `ndc_ir`, `schema` |
| `graphql_parser` | GraphQL operations as queries | `graphql`, `ndc_ir`, `schema` |
| `graphql_schema` | The GraphQL types of a database, and its rows as an answer | `graphql_types`, `graphql_parser`, `ndc_ir`, `schema` |
| `request_template` | Request bodies, URLs and headers with `{{$path}}` in them | `refusal`, `schema` |
| `events` | Triggers that record changes with the change, and their delivery | `refusal`, `schema`, `pg_wire`, `request_template` |
| `tenancy` | Who belongs to which tenant, isolation of a database, migrations | `refusal`, `schema`, `pg_wire` |
| `executor` | Runs queries and mutations | `sql_gen`, `pg_wire`, `ndc_ir`, `schema` |
| `engine` | A project compiled: roles, commands, endpoints, actions, remote schemas | all of these but `query_builder` |
| `importer` | Hasura v2 metadata as a project | `engine` and what it reads |
| `pg_gql` | All of the above under one name ([embedding](embedding.md)) | |
| `pg_gql_server` | The HTTP server, to start with features of your own ([applications](guides/custom-applications.md)) | `pg_gql`, general modules |

## Rules

- `build.zig` lists what a module may import. Anything else does not compile, and
  each module's tests are built with that list alone. `zig build test` covers every
  module of the package.
- A module is given its allocator, `std.Io` and settings. It reads no environment
  variable and picks no allocator. The server, the CLI and the C ABI do that.
- Write JSON with `json`, and read with it what may hold any value. The writer of
  `std.json` ends the process past 256 levels, and its parser knows no limit
  ([0055](decisions/0055-no-json-is-too-deep.md)). `check.py` finds what does otherwise.
- Log lines carry the module's name as their scope, so `std_options` can filter them.
- One state is not passed in: `pg_wire.trace` holds the current request's id for its
  thread, so that no call has to carry it. Leave it unset and it does nothing.
- `events` and `tenancy` use tables that `pg-gql setup` and `pg-gql event-triggers`
  write.
- Names may change before 0.1.0.

## When to split

A folder with files is the default. A part becomes a module only when one of these
is true today, not some day:

- A program without the rest of the engine would want it: `jwt`, `graphql_types`.
- Two modules need it, and neither should import the other: `json`.
- It keeps a dependency out of the rest: `pg_wire` and libpq.

Otherwise it stays a file. One user and a hundred lines is a file. So is a part
that means nothing without the engine's own tables. The same goes inside a module:
no interface with one implementation, no wrapper that only passes a call on, no
setting nobody has asked to change. When a split stops earning its place, fold it
back.
