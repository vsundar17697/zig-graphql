# pg-gql

[![CI](https://github.com/vsundar17697/zig-graphql/actions/workflows/ci.yml/badge.svg)](https://github.com/vsundar17697/zig-graphql/actions/workflows/ci.yml)
[![License: Apache 2.0](https://img.shields.io/badge/license-Apache%202.0-blue.svg)](LICENSE)

**A GraphQL and REST API over your PostgreSQL database, in one small server.**
You say in a JSON file which tables to serve and who may see which rows. pg-gql
answers queries, writes and live subscriptions from it, and can take over the
metadata and clients of a Hasura v2 project.

- **Small and fast.** Up to 9.6 times the throughput of Hasura v2, in about a fifth
  of the memory. [The numbers, and how they were measured](BRAG.md).
- **Permissions by row and column**, enforced the same over GraphQL, REST and embedded use.
- **More than tables:** subscriptions, actions, events, remote schemas, tenants,
  vector and text search, location.
- **Extensible in Zig.** Put your own commands in the same process and transaction, or
  [use its modules alone](docs/modules.md).

It runs on Linux, x86-64 and arm64, with glibc 2.35 or later, and on macOS to develop with.

> [!WARNING]
> **Not released yet.** No application has run on it in production.
> The [way to 1.0](docs/roadmap.md) says what is left.

## Quickstart

You need [Zig 0.17.1](https://ziglang.org/download/), Docker, Python 3.10 or later and libpq 14
or later (`brew install libpq`, or `apt install libpq-dev`).

```sh
git clone https://github.com/vsundar17697/zig-graphql.git && cd zig-graphql
docker compose up -d --wait      # PostgreSQL with a few albums, on port 15432
zig build
python3 test/bind.py pggql       # once: prepares the database
PG_GQL_DEV_MODE=true ./zig-out/bin/pg-gql-server
```

In another terminal:

```sh
curl http://127.0.0.1:8080/v1/graphql -H 'Content-Type: application/json' \
  -d '{"query": "{ album(limit: 2) { title artist { name } } }"}'
```

```json
{"data":{"album":[{"title":"For Those About To Rock We Salute You","artist":{"name":"AC/DC"}},{"title":"Let There Be Rock","artist":{"name":"AC/DC"}}]}}
```

Development mode permits everything, on this machine only. [Getting
started](docs/getting-started.md) goes on to add a role that sees less.

## Documentation

| To | Read |
|---|---|
| Learn by doing | [Getting started](docs/getting-started.md), then the [photos](examples/photos/README.md) example |
| Do one thing | [Guides](docs/guides/README.md): schema, permissions, sign-in, subscriptions, REST, tenants and more |
| Run it | [Deployment](docs/operations/deployment.md) and the rest of [operations](docs/README.md#operate) |
| Look something up | [Settings](docs/reference/configuration.md), [commands](docs/reference/cli.md), [what is served and what is not](docs/standard.md) |
| Leave Hasura v2 | [Importing a project](docs/importing.md) |
| Understand or change it | [Architecture](docs/architecture.md), [decisions](docs/decisions/README.md), [contributing](CONTRIBUTING.md) |

[All documentation](docs/README.md)

## What to use it for

It fits when your data is in **one PostgreSQL database** and people or programs
should read and change it through an API, each seeing only what they may.

| Use | What does it | Held by |
|---|---|---|
| **The backend of a web or mobile app**: lists, details, search, forms, likes, comments | Queries and writes made from your tables, with [rules for each role](docs/guides/permissions.md) | [`photos_test.py`](test/app/photos_test.py), a small Instagram in a browser; [`photos.py`](test/perf/photos.py) times it |
| **Software sold to many customers** | [Tenants that share tables](docs/guides/tenancy.md#tenants-that-share-tables), or [a database or schema each](docs/guides/migrations.md#isolation) | [`shared_rows_e2e.py`](test/cli/shared_rows_e2e.py), [`tenant_isolation_e2e.py`](test/cli/tenant_isolation_e2e.py), [`uses.py`](test/perf/uses.py) |
| **Moving off Hasura v2** on PostgreSQL, with its metadata and clients | [The importer](docs/importing.md), which names what it cannot convert | [`uwflow_app.py`](test/corpus/uwflow_app.py), a whole application on both; [`query_compare.py`](test/query/query_compare.py) and others |
| **Lists that stay current**: comments, orders, a dashboard's numbers, within about a second | [Subscriptions](docs/guides/subscriptions.md) and [streams](docs/guides/subscriptions.md#streams) | [`subscriptions_e2e.py`](test/http/subscriptions_e2e.py), [`streams_e2e.py`](test/http/streams_e2e.py) |
| **What is near, and what is in this area** | [PostGIS](docs/guides/extensions.md#location), with nothing to set up: nearest first page by page, within a distance, small outlines, the box for a map | [`extensions_e2e.py`](test/types/extensions_e2e.py), [`places.py`](test/perf/places.py) |
| **Search and "more like this"** by words, misspelt names or embeddings | [Text search, `pg_trgm` and pgvector](docs/guides/extensions.md), under the caller's own row rules | [`extensions_e2e.py`](test/types/extensions_e2e.py), [`uses.py`](test/perf/uses.py) |
| **Internal tools**, where each team sees different rows and columns | [Roles that combine](docs/guides/permissions.md#role-composition), allow lists and limits | [`permission_compare.py`](test/permission/permission_compare.py), [`controls_e2e.py`](test/permission/controls_e2e.py) |
| **One API over the database and services you have** | [Actions](docs/guides/actions.md), [remote schemas](docs/guides/remote-schemas.md#remote-schemas), and [a subgraph](docs/guides/remote-schemas.md#apollo-federation) for a gateway | [`action_compare.py`](test/mutation/action_compare.py), [`join_compare.py`](test/remote/join_compare.py), [`federation_compare.py`](test/federation/federation_compare.py) |
| **Telling other systems** that a row changed | [Database events](docs/guides/events.md), kept with the write and sent at least once | [`capture_e2e.py`](test/event/capture_e2e.py), [`delivery_e2e.py`](test/event/delivery_e2e.py) |
| **REST for partners** who do not want GraphQL | [Endpoints over stored operations](docs/guides/rest.md#rest-endpoints-over-stored-operations), with OpenAPI | [`openapi_e2e.py`](test/cli/openapi_e2e.py), [`uses.py`](test/perf/uses.py) |
| **Many readers of the same answers** | [Cached answers](docs/guides/graphql.md#cached-answers), shared through a Redis if there is one; [read replicas](docs/operations/scaling.md#read-replicas-and-rotated-secrets) | [`shared_cache_e2e.py`](test/operations/shared_cache_e2e.py), [`replica_e2e.py`](test/operations/replica_e2e.py), [`uses.py`](test/perf/uses.py) |

### What not to use it for

| If you need | Because | Use |
|---|---|---|
| Something proven in production today, or a vendor to call | It is not released, and no application has run on it for real yet | Hasura v2, or PostGraphile |
| MySQL, SQL Server, MongoDB, or several databases in one graph | It serves one PostgreSQL database | Hasura, Data API builder or GraphJin |
| Analytics over millions of rows, or large exports | A read answers at most 5,000 rows and 5 MB, and runs on your live database | A warehouse; `COPY` for exports |
| Updates in milliseconds: shared editing, cursors, games | Subscriptions look once a second | Your own WebSocket service |
| An app that works offline | Nothing is kept on the device | A sync engine: PowerSync, Electric or Zero |
| A stream of events at high volume, or a queue | Events are rows in PostgreSQL | Kafka, NATS or a cloud queue |
| Work that takes many steps, waits or retries for days | An action is one call | Temporal, or your own service |
| Jobs on a schedule | Not built, by choice | `pg_cron`, or your platform's scheduler calling an endpoint |
| Sign-up, passwords and user accounts | It checks tokens and issues none | authentik, Keycloak, Auth0 or any OpenID provider |
| Files and images | Rows hold their addresses | Object storage |
| One graph over many teams' GraphQL services | It can be one of the services, not the gateway | Apollo Router or WunderGraph Cosmo |
| A back office for editors, with drafts and workflow | The console is for operators | Directus or another CMS |

[Everything it lacks](docs/standard.md#not-provided).

### Making it yours

Start at the top, and go down only when you must: each step is more code to keep.

| To | Do | You write |
|---|---|---|
| Say who sees and changes what | [Roles in the metadata](docs/guides/permissions.md) | JSON |
| Add a filter, a distance or a rank from a PostgreSQL extension | [Declare the extension](docs/guides/extensions.md) | JSON |
| Give an operation its own address | [An endpoint](docs/guides/rest.md#rest-endpoints-over-stored-operations) | JSON, GraphQL |
| Add a value worked out from a row | [A computed field](docs/guides/schema.md#computed-fields) | An SQL function |
| Answer what the generated queries cannot | [A function](docs/guides/schema.md#functions) or [a native query](docs/guides/schema.md#native-queries) | SQL |
| Check a write, or run your own code in it | [Input validation](docs/guides/permissions.md#input-validation) or [an action](docs/guides/actions.md) | An HTTP handler, in any language |
| Do something after a write | [An event trigger](docs/guides/events.md) | An HTTP handler |
| Put business rules in the same process and transaction | [A command](docs/guides/custom-applications.md#commands), as in [`examples/reservations`](examples/reservations) | Zig |
| Use one part without the server | [The modules](docs/modules.md), or [the C interface](docs/embedding.md) (experimental) | Zig, or anything that calls C |

**How this list is kept.** A use is recommended only while a test holds it, and each
that is about speed has a load in the performance check. CI fails if a test named
here is gone or no longer runs for each change, or a link leads nowhere
([`check.py`](docs/decisions/check.py), [why](docs/decisions/0040-a-recommended-use-has-a-test.md)). A change to
what the engine does changes this list in the same pull request. What is tested, and
what is not: [testing](docs/testing.md).

## Contributing

Bug reports and pull requests are welcome: [CONTRIBUTING.md](CONTRIBUTING.md) has the
setup and the checks. Report vulnerabilities [privately](SECURITY.md).
Changes are in the [changelog](CHANGELOG.md).

## Licence

[Apache License 2.0](LICENSE). A release also holds the work of others, under
[their licences](THIRD_PARTY_NOTICES.md).
