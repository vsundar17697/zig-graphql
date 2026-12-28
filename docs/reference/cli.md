# Commands

`pg-gql` is the command-line tool, built to `zig-out/bin/pg-gql`. `pg-gql help <command>`
prints the usage of one. CI checks that no command is missing here.

- `<catalog>` is a schema snapshot, [exported by the server](../operations/metadata.md#serving-from-a-schema-snapshot).
- `<tenancy>` and `<targets>` are the files that [declare a project's isolation](../guides/migrations.md#isolation).
- `<url>` is the management listener, except for `request`. Set `PG_GQL_ADMIN_SECRET` for it.

## Start and develop an application

| Command | |
|---|---|
| `new <dir> --engine <path> --isolation database\|schema\|shared` | Makes an application of your own ([more](../guides/custom-applications.md#starting-an-app)) |
| `upgrade <dir> [--engine <path>]` | Brings the starter files up to date, except those you edited |
| `dev <app> [--port n] [--management-port n] [--reset]` | Runs an application with a PostgreSQL container ([more](../guides/custom-applications.md#local-development)) |
| `ops <app>` | Lists its operations |
| `call <app> <operation> [--args json] [--role r] [--session json]` | Runs one operation on the development database |
| `request <url> <path> [--role r] [--session json]` | Sends one REST request to a server ([more](../guides/rest.md#openapi-and-tooling)) |

## Databases and migrations

| Command | |
|---|---|
| `setup <tenancy> <targets>` | Binds databases to a project and its isolation. Safe to repeat ([more](../guides/migrations.md#isolation)) |
| `migrate <tenancy> <targets> <migrations dir>` | Applies pending migrations |
| `migrations <tenancy> <targets> <migrations dir>` | Lists applied and pending ones; exits 2 unless current |
| `baseline <tenancy> <targets> <migrations dir> <name>` | Adopts a populated database without running anything |
| `rollback <tenancy> <targets> <migrations dir> <name>\|none` | Undoes what came after a migration |
| `seed <tenancy> <targets> <seeds dir>` | Runs each data script once |
| `squash <migrations dir> <first> <last> <output dir>` | Joins a range of migrations into one file ([more](../guides/migrations.md#squashing-migrations)) |
| `sql <tenancy> <targets> <migrations dir> [--port n] [--origin url]` | Lets the console write and apply migrations ([more](../../console/README.md)) |
| `event-triggers <metadata> <catalog> <migrations dir> <version_name> [--previous <metadata>] [--tenancy <tenancy.json>]` | Writes the migration that captures events ([more](../guides/events.md)) |
| `tenants <metadata> <catalog> <tenancy.json>` | Checks that every tenant publishes the same schema ([more](../guides/tenancy.md)) |

## Review metadata offline

| Command | |
|---|---|
| `describe <metadata> <catalog> [--role r] [--after token] [--limit n]` | Shows what a role may do ([more](../operations/metadata.md#from-the-command-line)) |
| `plan <current> <candidate> <catalog>` | Compares two versions of the metadata |
| `test <metadata> <catalog> <cases.json>` | Checks cases that should be allowed or denied |
| `bundle <metadata> <catalog>` | Compiles metadata against a catalog |
| `show <metadata>\|<url> <key or name>...` | Prints one part, from a file or a server |
| `edit <metadata> <changes.json>` | Changes parts of a file and prints the result ([more](../operations/metadata.md#changing-a-part)) |

## Manage a running server

| Command | |
|---|---|
| `status <url> [revision]` | Shows the active revision ([more](../operations/metadata.md)) |
| `export <url> [revision]` | Prints the metadata of a revision |
| `apply <url> <metadata> --expect <revision> [--allow-breaking]` | Replaces the metadata |
| `change <url> <changes.json> --expect <revision> [--check] [--allow-breaking]` | Changes parts of it; `--check` only tries |
| `revert <url> <revision> --expect <revision>` | Goes back to an earlier revision |
| `reload <url> --expect <revision> [--allow-breaking]` | Reads the database again |
| `inconsistencies <url>` | Lists what the database no longer has |
| `explain <url> <request.json>` | Shows the SQL and plan of a query for a caller |
| `route <url> <route.json> --expect <revision>` | Adds or replaces one REST endpoint ([more](../guides/rest.md#openapi-and-tooling)) |
| `openapi <url> [--role r] [--against <document>]` | Prints the OpenAPI document |

## Import

| Command | |
|---|---|
| `import <metadata dir or .json> <catalog> <output.json> [--names names.json] [--remote-sdls <dir>]` | Converts Hasura v2 metadata ([more](../importing.md)) |
| `convert <metadata> <catalog> <dir> --project id --isolation m --clients <dir> [--names names.json] [--remote-sdls <dir>]` | Converts a whole v2 project ([more](../importing.md#standalone-project)) |
| `convert-migrations <v2 migrations dir> <output dir>` | Converts v2 migrations |
| `remote-sdls <metadata dir or .json> <dir>` | Fetches the schemas of a v2 project's remote services |
| `remote-schema <metadata> <name> [--out schema.graphql]` | Fetches a remote schema, or compares it with the committed one ([more](../guides/remote-schemas.md)) |
| `openapi-actions <document> <base-url> <out.json> [--operations a,b]` | Writes actions from an OpenAPI document ([more](../guides/actions.md#from-an-openapi-document)) |

## Other

| Command | |
|---|---|
| `version` | Prints the release, the standard and what it was built with ([more](../operations/deployment.md#releases-upgrades-and-restores)) |
