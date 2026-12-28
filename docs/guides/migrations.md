# Isolation and migrations

## Isolation

A project chooses `database`, `schema` or `shared` once, even with one tenant,
and every database it uses is locked to that choice before first use:

```bash
pg-gql setup tenancy.json targets.json
pg-gql migrate tenancy.json targets.json migrations
```

`targets.json` says where each target is:
`{"db-north":{"host":"db","port":5432,"user":"migrator","database":"shop"}}`.
The password comes from `PGPASSWORD` or libpq's password file. Setup and
migration use a role that may create schemas; the server's role needs no DDL.

The lock is a row in `pggql_control.project` (project, model, target) that
refuses updates. Setup is safe to repeat and to run twice at once; anything that
disagrees with the lock is refused, and another model means a new project and
moving the data. A database superuser can still remove the lock. `migrate` sends
each `.sql` file, in name order, to every database (`database`, `shared`) or
every tenant's schema (`schema`, with `search_path` set to it), and records it
there with its checksum. It changes nothing unless every target agrees with the
lock and the files. Each file runs in one transaction; one that commits for
itself is reported and needs inspection. PostgreSQL 14 or later.

In a `schema` project each file runs once per tenant. One that changes what the
schemas share starts with the line `-- pg-gql: once`: it runs once in each
database, without the tenant's `search_path`, so it names schemas itself, and
every tenant records it. Its down file runs when the last tenant rolls it back.

The console's SQL page writes and applies migrations through `pg-gql sql
tenancy.json targets.json migrations`, run where the files are
([0031](../decisions/0031-console-sql-runs-where-the-migrations-are.md)).

To keep a new or lagging tenant out until it has caught up, set `"release"` in
the tenant manifest to the newest migration the code needs. The server refuses a
tenant whose history lacks it (`TenantBehind`).

A migration waits 5 seconds for a lock and then fails whole, rather than holding
every later query behind it; a script may `SET LOCAL lock_timeout` itself. DDL
that PostgreSQL refuses inside a transaction, such as `CREATE INDEX
CONCURRENTLY`, is refused here too: run it by hand, outside the release.

```bash
pg-gql migrations tenancy.json targets.json migrations          # applied and pending; exit 2 unless current
pg-gql baseline tenancy.json targets.json migrations 0007_x.sql # adopt a populated database, running nothing
pg-gql rollback tenancy.json targets.json migrations 0007_x.sql # undo what came after, newest first; `none` undoes all
pg-gql seed tenancy.json targets.json seeds                     # each file once, whole or not at all
```

`baseline` needs an empty history. `rollback` needs a `<name>.down.sql` beside
each migration it undoes, and refuses before changing anything if one is
missing; a down file restores structure, not data a column held. Back up with
`pg_dump`: a restored database carries its lock and history, so the targets file
alone changes. Test the restore.

The server refuses to start on a database with no lock, when project, model or
target differ, or when a `schema` project runs without tenancy. A server started from a schema snapshot while the database is away
checks each connection before using it. The C library loads only a set-up
database, and binds tenants only in `database` projects. Zig hosts that use the engine without
`server.Server` call `engine.isolation.read` and `admit` themselves.

## Squashing migrations

```sh
pg-gql squash migrations 0001_orders.sql 0007_index.sql squashed
```

writes `squashed/`, a new migrations directory with that range as one file under
the last one's name. The source is left as it was; replace it once you have run
the new one against an empty database, since statements that cannot share a
transaction (a new enum value and its first use) fail only then. A database that
ran all the files runs nothing, a new one runs the combined file, and one part
way through is refused (`PartlySquashed`): migrate it with the old directory
first. The combined file can be undone only if each file could. A database first
migrated from it cannot use the directory it replaced. A shared (`once`) step
and an earlier squash are not squashed again.
