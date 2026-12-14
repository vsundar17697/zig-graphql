# 0020: Remote joins run after the rows

Status: accepted and implemented. Covers G5.03.

## Context

v2's remote relationship puts a remote schema's field on a table: column values
become its arguments. Against v2.50.3:

- one document per relationship field, one alias per distinct key; a null key
  is not sent and answers null;
- a failing service fails the whole response, including a mutation that has
  already committed, without saying that it has;
- a role needs no permission on the joined columns;
- a join's key replaces a role's `@preset` on that argument, so a role preset
  to its own row reads any row through a join.

## Decisions

**Declared as v2 writes it.** `remote_relationships` names the table, the field,
the remote schema and the path of remote fields, `"$column"` binding a column.
Names along the path are the service's own.

**The key is planned, not granted.** The operation is rewritten before planning:
a join field becomes hidden key columns, which column permissions do not check,
as v2's do not. Row filters still apply. No client input can name such a column.

**Remote calls hold no connection.** Joins run when the rows are read, or the
write committed, and the connection is back in the pool.

**A role has a join only if it could have written the call.** The role's schema
must have the path and every bound argument, so an argument preset for the role
takes the join away rather than being overridden.

**Failure costs the joined field only.** It is null on the rows concerned, with
an error at the path of the first row for each key. After a mutation the error
says the write committed. A join field is therefore nullable.

**Fan-out is bounded.** More distinct keys than `max_keys` (1000) in one field
of one operation is an error, before anything is sent.

## Not built

Joins from a remote type to a table or to another remote, and between database
sources: a server has one database. C5 stays Partial for them. A join selected
beneath an action's relationship is refused before the handler is called.
