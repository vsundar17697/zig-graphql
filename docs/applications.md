# Building an application

An application owns its executable. It depends on the `pg_gql` package,
registers its features and serves them with `pg_gql_server.run`. The stock
server is the same call with nothing registered.
[`examples/reservations`](../examples/reservations) is a complete one;
`scripts/app-test.sh` builds and tests it.

```zig
pub fn main() !void {
    try server.run(.{ .modules = &.{reservations.module} });
}
```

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

`server.run` serves until the process ends. A host that needs more uses
`server.Server`: `start`, then `stop`, which stops admitting, finishes the
requests in progress and releases everything. Servers share no state, so one
process may run several, each with its own `Config.environment`.

## Not yet provided

REST bindings, queries as commands, non-scalar arguments, signal handling in
`run`, and applying migrations. Apply them with your own tool.
