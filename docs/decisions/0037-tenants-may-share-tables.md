# 0037: Tenants may share tables

Status: accepted and implemented, 24 December 2026. It completes the third
isolation model of [tenant routing](../production/tenancy.md).

## Decisions

**One server serves every tenant.** A database or a schema per tenant keeps a
server each. Where tenants share tables there may be thousands, made while the
server runs, so the tenant is read for each request from the verified session.

**The project says whose a row is, once.** `tenancy.json` names the column; each
compiled table is told it. Roles do not repeat it, so a forgotten filter cannot
open a table.

**The rule is held where permissions become conditions.** Every table a request
or a rule enters, by a field, a relationship, an order, `_exists` or a write's
scope, passes one function that adds the tenant. Lists, totals, pages, streams,
subscriptions, REST and upserts have no rule of their own. The engine sets the
column on insert; no caller may name it in a write, whatever a role was granted.

**What cannot be held so stops the server.** A table with no tenant column that
is not declared global, a write grant on a global table, a native query, a
function that writes and is not told the session, an unauthenticated role. The
alternative, a warning, is read after the leak.

**Membership is the application's own table,** asked on each request, or its
issuer's signed claim. Tenants are not listed in a file.

**Not PostgreSQL's row security.** It would need a setting for each transaction
on a pooled connection and a role that does not own the tables. An application
may add it beneath; nothing here depends on it.

## Limits

- Event triggers and asynchronous actions are refused for now: their queue
  records the tenant of a schema or a database, not of a row.
- SQL the application writes is trusted: query functions' bodies over other
  tables, computed fields that return one value, typed commands.
- A unique or foreign key without the tenant column tells one tenant that
  another's value exists, and a cascade through one can reach another's rows.
  The server warns of such references at start.
- The C library refuses these projects.

## Tests

`test/cli/shared_rows_e2e.py` gives three tenants the same keys, asks one
shared server and a server over each tenant's own database the same reads and
writes, and requires equal answers and equal rows. It then tries
what must be refused: another's rows by key, filter, global ID, cursor, upsert,
entity and claim, and projects that cannot be held to a tenant. Taking the tenant
out of reads, looked-into tables, rule relationships or write scopes, one at a
time, makes it fail. `src/tenancy/root.zig` holds the unit tests of the manifest.
