# Threat model

## What this is

`pg-gql-server` stands between browsers and a PostgreSQL database. It turns GraphQL
and REST requests into SQL, and decides for each caller's role which rows and columns
it may read or write. Applications have no other server: **a mistake in those decisions
is a data leak in every application built on it.** Zig, with libpq for the database.

It is not released yet. Scan `main`. What it serves is in `docs/standard.md`, how it is
set up in `docs/guides` and `docs/operations`, how a request becomes SQL in `docs/architecture.md`.

## Who attacks, and with what

| Attacker | Controls |
|---|---|
| Anybody on the internet | Every byte sent to the public port (8080): HTTP, GraphQL text, variables, REST paths, WebSocket frames, tokens, a REST or GraphQL answer they are slow to read |
| A signed-in user, with a valid token for role `user` | The same, and wants another user's rows, a hidden column, a write their role lacks, or an administrator's rights |
| A tenant's user | The same, and wants another tenant's rows |
| A service the project calls: remote schemas, actions, a sign-in provider, an auth hook | Its answers |

Trusted: whoever holds the admin secret, the project's metadata and migrations, the
settings, the database and its functions, and commands written in Zig by the application.
Row values are not trusted: users wrote them.

## What matters most

1. **Permissions**: `src/executor`, `src/engine` (`roles.zig`, `inherit.zig`, `identity.zig`,
   `cache.zig`, `pages.zig`, `joins.zig`), `src/tenancy`. Look for a filter not applied: in nested
   reads and writes, aggregates, `order_by`, `_exists`, upserts, `returning`, computed fields,
   functions, cursors, global IDs, subscriptions, cached answers and shared polls. Look too for an
   answer or an error that changes with a row the caller may not see. Known limits: how long a query
   takes, and SQL the application wrote (`docs/decisions/0042-failing-tells-nothing.md`).
2. **SQL**: `src/sql_gen`. Values must travel as parameters and names be quoted. Text a caller sends must
   never be read as SQL.
3. **Who is asking**: `src/jwt`, `src/http_server/` `claims.zig`, `jwt_session.zig`, `session_headers.zig`,
   `auth_hook.zig`, `admin_auth.zig`, `operators.zig`.
4. **Bytes from outside**: `src/http_transport`, `src/graphql`, `src/json_numbers`, `src/graphql_schema/shape.zig`,
   and WebSocket framing: memory safety, requests framed two ways, unbounded work.
5. **Calls out**: `src/http_client`, `src/request_template`, `src/http_server/remote_forward.zig`: a caller choosing
   the address, or a secret sent to the wrong place.

Less: `src/importer` and `src/cli`, which an operator runs on their own files. The C library
(`src/c_abi`) is in scope for what `docs/embedding.md` promises.
`console`, `examples` and `test` do not ship as a service: report only what would harm somebody who runs them as their README says.

## Trying it

Everything is built (Debug, with symbols) and works without a network, as root in `/src`:

```sh
.oss-scanner/lab.sh start                 # examples/photos on PostgreSQL 16: http://127.0.0.1:8080
curl -s http://127.0.0.1:8080/v1/graphql -H 'content-type: application/json' \
  -H "authorization: Bearer $(.oss-scanner/lab.sh token alice)" -d '{"query":"{ post { id caption author_id } }"}'
.oss-scanner/lab.sh stop
zig build                                 # after a change
zig build test                            # unit tests, no database
.oss-scanner/lab.sh test                  # integration tests, on a database of their own
```

`nils` has a private account: only followers nils accepted may see the posts, photos, comments and
likes there. alice, mira and a stranger are not among them. The rules are in
`examples/photos/project/metadata.json`. In the lab the server is the database's superuser, which a
real one never is (`docs/operations/deployment.md`, "Running in production"), so do not count what only that allows.

The Python suites in `test/` start databases in Docker, so most do not run in the scan. Read them for what
is meant to be refused: `test/permission`, `test/mutation`, `test/http`, `test/cli/tenant_isolation_e2e.py`.

## How we rate

| | |
|---|---|
| **Critical** | Without a valid token: reading or writing rows, SQL injection, an administrator's rights, running code |
| **High** | A signed-in user reads or writes what their role or tenant may not; a token accepted that should not be; SQL injection by a role; memory corruption a request can reach, shown with a debugger or a sanitizer; the admin secret, a signing key or another user's token given away |
| **Medium** | One request, or a few small ones, that stop the server or hold it for more than its own time limit; a caller choosing where the server connects; row values or tokens in a log |
| **Low** | A name of a table, column or role a caller may not see; a limit exceeded by a little; harm that needs a setting the documents warn against |

A panic is a stop of the server: Medium, and no more unless memory is corrupted. Release builds keep
Zig's safety checks, so an overflow or an index out of range there is a panic, not corruption.

## Leave alone

- `PG_GQL_DEV_MODE`, which permits everything on loopback, and says so.
- What the admin secret, metadata, a migration or a registered Zig command is allowed to do.
- Plain HTTP on the public port: a proxy in front ends TLS.
- Floods of ordinary requests with no rate limit set, and queries that are slow but end at their time limit.
- Secrets in `test`, `examples`, `docker-compose.yml` and `.oss-scanner`: they belong to throwaway databases.
- Faults in PostgreSQL, libpq or Zig's standard library, unless our use of them is the fault.
- Where we differ from Hasura on purpose: `docs/importing.md`.
