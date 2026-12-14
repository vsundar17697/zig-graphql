# 0021: Events are captured by triggers a migration installs

Status: accepted and implemented for G5.04. Delivery is G5.05.

## Context

A v2 event trigger records each insert, update and delete of a table, whoever
made it, in the writer's transaction. v2 installs the database triggers itself
when metadata is applied, which takes a server that may change the schema.

Against v2.50.3:

- an update fires only when a watched value changed: by value for listed
  columns, except that `json` compares its text; with no list, the whole row,
  byte for byte where the table has a `json` column;
- the payload is the whole row unless columns are named, on every operation;
- the writing transaction's `hasura.user` is the event's session;
- `TRUNCATE` and rolled back writes record nothing.

## Decisions

**Declared in metadata, installed by migration.** `event_triggers` names the
table and operations. `pg-gql event-triggers` writes the script and its undo,
which are reviewed and applied by `pg-gql migrate` like any other. The server
keeps no DDL right.

**The event table is pg-gql's.** `pg-gql setup` creates
`pggql_control.event`. The trigger functions run as their owner and may not be
executed by others, so a role that may write a table records events without
being able to read, forge or drop them. Whoever may alter a captured table can
have its owner run their code, through a type's cast to `json`: give that right
only to the migration role.

**A project is not served without its triggers.** At start and on activation,
each declared trigger must exist, be enabled and hold the generated body, and no
managed trigger may be left in a served schema. A running server reports a
missing or disabled one as breaking drift. It tolerates a changed body, which is
what rolling out a release looks like to the release before it. A project with
event triggers therefore needs its database to start, snapshot or not.

**Triggers read no column types.** A column added later is in the next payload,
and one of any type can be compared without failing the write.

**One script for every tenant.** Tables in `public` are left to the search path,
and an event's `scope` is the schema that was written.

## Differences from v2

A write is never refused because `hasura.user` is not JSON: the event has no
session. With no column list, a number rewritten with another scale is a change
even where the table has no `json` column.

## Not built

Delivery, retries, manual invocation, retention and importing v2's event
triggers (G5.05): an imported one would record what nothing delivers.
