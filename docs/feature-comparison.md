# The market, feature by feature

Reviewed 24 December 2026, against `0.1.0-rc1`. It replaces the comparison of
6 December, which described a much smaller engine.

**How far to trust it.** Our column is from [standard.md](standard.md),
[the guides](guides/README.md) and tests against Hasura v2. The others are
from their own documentation, read through a search index and not run here.
`*` is background knowledge that was not looked up again. `?` was not found.
Check a cell before quoting it in public.

## Who is in it

| Engine | What it is | State |
|---|---|---|
| **Hasura v2** | GraphQL over databases, Haskell | Maintained; [2.45 is supported to December 2027 and 2.50 to December 2028](https://hasura.io/docs/2.0/policies/versioning/). Caching, read replicas and rate limits are paid |
| **Hasura DDN (v3)** | A new product, with connectors and a federated graph | [No upgrade in place from v2](https://hasura.io/docs/3.0/upgrade/guide/). Priced per model: [$5 or $30 a month each](https://hasura.io/blog/for-the-models-that-matter-hasura-ddn-model-based-pricing) |
| **Constellation** (Nhost) | Serves v2's metadata, Go | [Alpha, opt-in](https://docs.nhost.io/products/graphql/constellation), 0.9.0 of 22 December 2026 |
| **PostGraphile v5** | GraphQL from a PostgreSQL schema, Node | [Stable since March 2026](https://postgraphile.org/news/2026-03-24-v5-published/), MIT |
| **Data API builder** (Microsoft) | REST, GraphQL and MCP over databases, .NET | [2.1, October 2026](https://devblogs.microsoft.com/azure-sql/data-api-builder-2-1-5-json-and-vector-data-type-support-and-more/) |
| **pg_graphql** (Supabase) | A PostgreSQL extension, Rust | Live, but [off by default in new Supabase projects](https://supabase.com/changelog/42180-breaking-change-pg-graphql-no-longer-enabled-automatically-within-approx-3-weeks-from-today) |
| **PostgREST** | REST over PostgreSQL, Haskell | [16.8](https://github.com/PostgREST/postgrest/releases), active |
| **Directus** | A content back office with REST and GraphQL, Node | v12. [Source-available licence since v12](https://directus.com/resources/directus-v12-license-change) |
| **GraphJin** | A GraphQL to SQL compiler, Go | Active; now [presented as data access for AI agents](https://github.com/dosco/graphjin) |

**Beside us, not against us.** Gateways sit in front of an engine: Apollo Router,
[WunderGraph Cosmo](https://wundergraph.com/cosmo/features) (Apache-2.0) and
Hive. We can be a subgraph of them. Sync engines keep a copy in the client:
[Zero 1.0](https://infoq.com/news/2026/06/zero-version-1), PowerSync and
Electric. AWS AppSync can start an API from
[Aurora tables](https://docs.aws.amazon.com/appsync/latest/devguide/rds-introspection.html),
on AWS only.

**Gone.** [Grafbase](https://github.com/grafbase/grafbase) was bought by The Guild
and archived. [Gel](https://vercel.com/marketplace/gel) (EdgeDB) joined Vercel and
closed its cloud; its code stays open.

## Features

● built in · ◐ partly, by a plugin, or paid · ○ no · ? not found

### Data

| | Ours | v2 | DDN | Constell. | PostGraphile | DAB | pg_graphql | PostgREST | Directus | GraphJin |
|---|---|---|---|---|---|---|---|---|---|---|
| Databases other than PostgreSQL | ○ | ● | ● | ◐ SQLite | ○ | ● | ○ | ○ | ●* | ● |
| Filters over relations | ● | ● | ●* | ● | ◐ plugin | ●* | ◐* | ●* | ●* | ●* |
| Aggregates | ● | ● | ● | ● | ◐ plugin | ◐ new | ◐ opt-in | ◐ opt-in | ●* | ●* |
| Upsert | ● | ● | ? | ● | ◐ plugin | ◐* REST | ○ planned | ● | ? | ●* |
| Nested writes | ● | ● | ? | ● | ◐ plugin | ○ on PostgreSQL | ○ planned | ○* | ● | ●* |
| SQL functions as fields | ● | ● | ●* | ● | ● | ◐* | ● | ● | ○* | ●* |
| Computed fields | ● | ● | ? | ◐ | ● | ? | ●* | ● | ? | ? |
| Native queries | ● | ● | ● | ○ | ◐* code | ○* | ○* | ○* | ○* | ? |
| Nearest-vector search without SQL | ● | ○ | ○ | ? | ◐ plugin | ? | ? | ○* | ? | ? |

### Interfaces

| | Ours | v2 | DDN | Constell. | PostGraphile | DAB | pg_graphql | PostgREST | Directus | GraphJin |
|---|---|---|---|---|---|---|---|---|---|---|
| GraphQL | ● | ● | ● | ● | ● | ● | ● | ○ | ● | ● |
| REST | ● | ● | ◐ plugin | ○ | ○* | ● | ○ | ● | ● | ● |
| OpenAPI | ● | ●* | ? | ○* | ○* | ●* | ○ | ● | ●* | ● |
| **MCP, tools for AI agents** | **○** | ○ third-party | ◐ PromptQL | ◐ Nhost's own | ? | ● | ? | ? | ● | ● |
| Live queries | ● | ● | ◐ beta | ● | ○ planned | ○ | ? | ○* | ◐ change events | ● |
| Streams from a cursor | ● | ● | ○ planned | ●¹ | ◐* events | ○ | ? | ○* | ◐ | ? |
| Subgraph of a federation | ● | ●* | ●* | ? | ? | ? | ? | ○ | ○* | ? |
| Remote schemas | ● | ● | ●* | ● | ○* | ○* | ○ | ○ | ○* | ◐* |
| Global IDs and connections | ● | ●* | ●* | ? | ● | ◐* | ● | ○ | ○* | ? |

¹ From its changelog ("harden stream cursors"); its documentation does not say so.

### Logic and events

| | Ours | v2 | DDN | Constell. | PostGraphile | DAB | pg_graphql | PostgREST | Directus | GraphJin |
|---|---|---|---|---|---|---|---|---|---|---|
| Webhooks as fields (actions) | ● | ● | ◐ connectors | ○ | ◐ code | ○* | ○ | ○ | ◐* flows | ? |
| Events when rows change | ● | ● | ○ planned | ○ | ○* | ○* | ○ | ○ | ●* flows | ? |
| Scheduled jobs | ○ | ● | ? | ○ | ◐* Worker | ○* | ○ | ○ | ●* flows | ? |
| A library in your own program | ◐ Zig | ○ | ○ | ○ | ● Node | ○ | ○ | ○ | ○* | ● Go |

### Access and running it

| | Ours | v2 | DDN | Constell. | PostGraphile | DAB | pg_graphql | PostgREST | Directus | GraphJin |
|---|---|---|---|---|---|---|---|---|---|---|
| Row and column rules | ● | ● | ● | ● | ◐ PostgreSQL's | ● | ◐ PostgreSQL's | ◐ PostgreSQL's | ● paid in part | ●* |
| Inherited roles | ● | ● | ? | ○ | ◐* PostgreSQL's | ? | ◐* PostgreSQL's | ◐* PostgreSQL's | ●* policies | ? |
| Allow list | ● | ●* | ? | ○ | ◐ plugin | ? | ○* | ○ | ? | ● |
| Depth and cost limits | ● | ●* | ? | ? | ◐ paid (v4) | ◐* depth | ? | ○* | ● | ? |
| Rate limits | ● | ◐ paid | ? | ? | ? | ? | ○* | ○* | ●* | ? |
| Cached answers | ● and Redis | ◐ paid | ? | ? | ? | ● and Redis | ○* | ○ | ●* | ? |
| Read replicas | ● | ◐ paid | ? | ? | ? | ? | ○ | ? | ? | ●* |
| A database or schema per tenant | ● | ◐ paid* | ? | ? | ◐* code | ○* | ○* | ◐ schema* | ○* | ? |
| Migrations and rollback | ● | ● | ○* | ◐ Hasura's | ◐* separate | ○* | ○* | ○* | ◐* | ●* |
| Console | ● | ● | ● | ◐ Hasura's | ◐ explorer | ◐ VS Code | ◐ Supabase's | ○ | ● | ●* |
| Single sign-on for operators | ● | ◐ paid | ◐* | ○ | ○ | ○ | ◐* | ○ | ◐ paid | ? |

How fast ours and v2 are, and where their answers were compared:
[assessment](production/assessment.md#against-hasura-v2503).

Resident memory: ours starts at 18 MB, and held 48 MB against v2's 247 MB after
the same reads ([journal](production/journal.md)). Nhost reports
[about 15 MB for Constellation against 180 MB for Hasura](https://nhost.io/blog/introducing-constellation)
on its own traffic. The two were not measured together, so we may not claim to be
the smallest.

## What it says

1. **The place to take is open v2.** Teams on v2 have no upgrade in place, and
   what they need in production is paid. Of the engines here, only
   Constellation reads their metadata too, and it leaves actions, events, REST,
   allow lists, inherited roles and native queries to Hasura. We serve all of
   those. It is ahead of us in use: it runs in production, and we do not.
2. **MCP is the most common thing we lack.** Data API builder, Directus and GraphJin have it,
   and so do the Apollo and Cosmo gateways. Ours has none.
3. **Vector search is open to all.** v2 and DDN need SQL for it; PostGraphile a
   third party's plugin. Ours has it since 24 December 2026, by [declaration](guides/extensions.md).
4. **We are narrow on databases.** v2, DDN, Data API builder and GraphJin serve
   several. That matters to some buyers and not to teams on PostgreSQL.
5. **We lack scheduled jobs**, by decision. An application moving from v2 may
   have them: the first one tried here has 16.

## What we take on

Decided with the owner on 24 December 2026. The aim is an engine that teams on
PostgreSQL can run in production today, not one that has every feature here.

| # | Work | Why | Done when |
|---|---|---|---|
| 1 | **Tenants that share tables** | The most common shape of a SaaS database | [Done](guides/tenancy.md#tenants-that-share-tables): no query rule reaches another tenant's rows |
| 2 | **Extensions** | A way to add operators, types and functions that the engine does not know, starting from PostgreSQL's own extensions | [Done](guides/extensions.md): PostGIS, vector and text search are built on it, under a role's row rules and using the index |
| 3 | **Shared cache** | Each server had its own | [Done](guides/graphql.md#cached-answers). Optional: with a Redis attached, replicas share answers; without it, or when it is lost, only speed changes |

Not taken on now:

- **An MCP server.** An agent can call the GraphQL and REST APIs, with a role,
  limits and an audit log, as any caller does.
- **Scheduled jobs.** `pg_cron` runs SQL on a schedule, and the platform's
  scheduler can call an endpoint.
- **A second database.** PostgreSQL only.
- **Storage, user accounts, functions and being a gateway,** as before.
