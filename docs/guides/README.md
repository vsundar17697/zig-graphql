# Guides

Each covers one job. For a first run, see [getting started](../getting-started.md).

## Your data

| Guide | Covers |
|---|---|
| [Tables, relationships and functions](schema.md) | Which tables are served and under what names, writes, column types, SQL functions, computed fields, native queries |
| [Extensions, search and location](extensions.md) | pgvector, text search, `pg_trgm`, PostGIS |
| [Isolation and migrations](migrations.md) | Setting a database up, applying migrations, undoing and squashing them |

## Who may do what

| Guide | Covers |
|---|---|
| [Authentication](authentication.md) | Tokens, several issuers, webhooks, the admin secret |
| [Roles and permissions](permissions.md) | Columns, row rules, presets, checks, validation, allow lists, rate limits |
| [Tenants](tenancy.md) | A database, a schema or a column for each customer |

## The API

| Guide | Covers |
|---|---|
| [GraphQL over HTTP](graphql.md) | Requests, batches, persisted documents, cached answers |
| [Subscriptions](subscriptions.md) | Live queries and streams |
| [Cursor pages and global IDs](pagination.md) | Paging, stable IDs, moving from Relay |
| [REST endpoints and OpenAPI](rest.md) | Endpoints over stored operations |

## Your own logic and services

| Guide | Covers |
|---|---|
| [Actions](actions.md) | Fields that your HTTP handler answers |
| [Database events](events.md) | Calls to a webhook when a row changes |
| [Remote schemas and federation](remote-schemas.md) | Other GraphQL services beside your tables |
| [Building an application in Zig](custom-applications.md) | Commands in the same process and transaction |
