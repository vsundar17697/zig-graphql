# Architecture

pg-gql turns a GraphQL, REST or Zig request into one parameterized SQL statement for
each root field, and lets PostgreSQL build the JSON answer. This page is for people who
want to change it. [Production architecture](production/architecture.md) has the
target design and the Zig rules in full.

## The path of a request

```mermaid
flowchart TD
    G[GraphQL over HTTP or WebSocket] --> A[Verify the caller, tenant and limits]
    R[REST endpoint] --> A
    A --> P[Parse, and check against the role's own schema]
    P --> I["Query as data (ndc_ir), with the role's row rules added"]
    Z[Zig or C host] --> P
    I --> S["SQL and parameters (sql_gen)"]
    S --> E["Run on a pooled connection (executor, pg_wire)"]
    E --> D[(PostgreSQL)]
    D --> J[JSON answer]
```

Metadata and the database's catalog are compiled once, into a schema and policies for each
role. Requests use the compiled revision. A request finishes under the one it started with.

## Modules

`build.zig` gives each module the list of what it may import; anything else does not
compile. An arrow means "imports". Some arrows that another path implies are left out.

```mermaid
flowchart TD
    server[pg_gql_server] --> all[pg_gql]
    server --> jwt & http_client
    jwt --> http_client
    http_client --> http_transport
    all --> importer & engine & query_builder
    importer --> engine
    engine --> graphql_schema & executor & events & tenancy
    graphql_schema --> graphql_parser & graphql_types
    graphql_parser --> graphql & schema
    query_builder --> schema
    executor --> sql_gen & pg_wire
    events --> request_template & pg_wire
    tenancy --> schema & pg_wire
    request_template --> schema
    sql_gen --> schema
    schema --> ndc_ir & refusal
    ndc_ir --> json_numbers
    graphql --> json_numbers & refusal
    graphql_types --> graphql
```

[What each module gives](modules.md), and when a part may become one.

## Why the boundaries are there

- **`ndc_ir` is the hub, and depends only on `json_numbers`.** It has no I/O and does not
  know what produced a `Query`. `graphql_parser` and `query_builder` do not import each
  other, and both must produce the same `ndc_ir.Query` for the same question.
  [Decision 0004](decisions/0004-schema-reconciliation-runtime-validation.md) says how both
  stay in step with the schema.
- **`sql_gen` is a pure function** from a query and a schema to SQL text and parameters.
  It can be tested without a database. It is also the boundary against SQL injection:
  values are only ever `$N` parameters, never part of the text.
- **`pg_wire` knows nothing of queries.** It runs parameterized SQL through libpq and hands
  back rows. Pooling, prepared statements and cancelling change here alone.
- **`executor` joins the two.** PostgreSQL shapes the result as JSON
  ([0003](decisions/0003-json-shaping-sql-in-generator.md)), so it does not rebuild
  trees from rows.
- **`engine` holds what a project means:** roles, commands, endpoints, actions and remote
  schemas. Every way in uses it, so a permission is enforced in one place.
- **The server and the C ABI are consumers.** They adapt the same core to HTTP and to C.

## Memory

A request allocates from an arena that is freed as a whole when the request ends. Compiled
schemas are immutable and shared between threads. [Embedding](embedding.md) has the
ownership rules for hosts.

## Read next

- [Decisions](decisions/README.md): each choice, what was rejected, and its tests
- [What is tested](testing.md)
- [Contributing](../CONTRIBUTING.md)
