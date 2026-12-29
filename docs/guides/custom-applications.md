# Building an application in Zig

An application owns its executable. It depends on the `pg_gql` package,
registers its features and serves them with `pg_gql_server.run`. The stock
server is the same call with nothing registered.
[`examples/reservations`](../../examples/reservations) is a complete one;
`scripts/app-test.sh` builds and tests it. [`examples/photos`](../../examples/photos),
a small Instagram, needs no executable of its own: the stock server and a browser.

```zig
pub const std_options = server.std_options;

pub fn main(init: std.process.Init.Minimal) u8 {
    return server.main(init, .{ .modules = &.{reservations.module} });
}
```

`server.main` gives the executable `--help` (every `PG_GQL_*` setting with its
default), `--version`, and a one-line startup error with exit status 1.
`server.run` is the same without them, for hosts that parse their own
arguments.

`server.std_options` exports the application's log lines with the server's
([telemetry](../operations/telemetry.md)) and keeps threads small. Without it
the server works the same and takes more memory where many requests wait for
other services. To change an option, name its `logFn` and `signal_stack_size` in
options of your own.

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

Errors are `application/problem+json` with `status`, a stable `code`,
`requestId`, and `detail` where there is more to say: 400, 401 with
`WWW-Authenticate`, 403, 404, 406, 408, 409 for `reject` or a reused key, 411,
412, 413, 415, 422, 428, 429, 500 and 503 with `Retry-After`. `ctx.reject("not_found")` answers 404; use it for a missing row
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

## Limits

Non-scalar arguments. The server applies no migrations: a release runs
`pg-gql migrate` with a role that may change the schema, then starts the server with one that may not.
