# Embedding pg-gql

Zig and C hosts run the same planner as the server. A role sees the same
schema, rows and denials through every entry point. The programs in
[`test/embed`](../test/embed) and [`test/zig-consumer`](../test/zig-consumer)
exercise every rule below; run them with `scripts/embedding-test.sh`.

## Trust

The host authenticates users. It passes a role name and verified claims; the
engine cannot check them. A call without a session (`pg_gql_query_graphql`,
or a `null` Zig session) is trusted operator access with no policy. A host that
holds database credentials can bypass the engine: this is not a sandbox.

For a database on another host use `pg_gql_connect_verified`, or in Zig set
`ssl_mode = .verify_full` with a CA file. The defaults verify nothing.

## Ownership

| Value | Owner and lifetime | Threads |
|---|---|---|
| Schema (`PgGqlSchema`, `engine.Project`) | Immutable once built. Zig: lives in the arena given to `compileProject`. Free after the last call that uses it | Share freely |
| Connection (`PgGqlConnection`, `Pool.Lease`) | One call at a time. Zig: release each lease exactly once | One; cancel excepted |
| Pool | Deinit after every lease is released (asserted) | Share freely |
| Result (`PgGqlQueryResult`, `std.json.Parsed`) | Borrows nothing from the schema or connection and may outlive both. Free exactly once | One at a time |
| Strings from `pg_gql_result_json` | Owned by the result | As the result |
| `pg_gql_last_error` | Per thread, overwritten by that thread's next failure | Per thread |

In Zig, write a result with `pg_gql.json.text`. `std.json.Stringify` ends the process where
a stored value nests past 256 levels.

Arguments are copied or used only during the call. Two schemas in one process
are independent engines, even when they name the same role differently.

## Failures and bounds

The C library loads only a database that `pg-gql setup` has bound to a project.
Every connection has a 30 second statement timeout unless a Zig host asks for
none. A C connection also has the server's default row
and byte limits. It has no whole-call deadline: run a timer and cancel. Zig
hosts may set `deadline_ms` on a leased connection. A thread that calls the C library needs
256 KB of stack, however deep the values that it reads nest. Threads that do not call it
lose nothing to it.

Metadata that cannot be kept is refused whole. What is wrong with it and where, such as
`'titel' is no column or relationship of 'todo' at $.roles.user.todo.predicate.titel`, is
in the last error in C, and in Zig in the `engine.Refusal` that you may pass to
`compileProject`.

A failed write was rolled back, except `CommitUnknown`, which may or may not
have been applied: verify before retrying. In Zig call `markBrokenUnless` with
the error before releasing, and `engine.refusalOf` for the code and words that
the server would answer with. In C those are the last error, as `<code>: <words>`:
close and reconnect after `postgres-error`, `deadline-exceeded` or
`commit-unknown`.

## Shutdown

Stop admitting calls. To interrupt one in flight, call `pg_gql_cancel` (Zig:
`Connection.cancel`) until it returns, because a cancel between statements does
nothing. Join the calling threads, then free schemas and close connections or
pools. Exiting the process without this is safe for the database, which rolls
back the open transaction, though a write already committing may still land.

## Binding a role

- **Zig** uses `pg_gql.engine`: `compileProject`, then `planDocument` with `executor.run`, or
  `planMutationDocument` with `executor.runMutation`.
- **C** uses `pg_gql_load_project`, `pg_gql_query_graphql_as` and `pg_gql_mutate_graphql_as`.

Direct executor calls, like `pg_gql_query_graphql`, have no policy ([trust](#trust)).
