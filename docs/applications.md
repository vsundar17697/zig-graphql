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

## Not yet provided

REST bindings, queries as commands, non-scalar arguments, app routes and
services, and applying migrations. Apply them with your own tool.
