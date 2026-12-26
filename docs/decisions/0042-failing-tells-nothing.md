# 0042: A query that fails tells nothing of a hidden row

Status: accepted and implemented, 26 December 2026. Found in our own security review.

A read joins two conditions: what the role may see, and what its caller asked for.
PostgreSQL tries them in the order it finds cheapest. Some conditions fail on some
values: a `LIKE` pattern that ends in a backslash, a strict JSON path, a distance from a
point of another coordinate system. Tried on a hidden row, one that fails tells that the
row is there, and beside `{name: {_eq: "..."}}` what it holds. With tables shared by
tenants, the row could be another tenant's. Hasura v2 joins them the same way.

## Decisions

**Ask again with the rule first, only when it failed.** The statement runs as before, on
its indexes. If PostgreSQL fails on a value, it runs once more with the caller's condition
inside `CASE WHEN rule THEN ... END`, which PostgreSQL evaluates in that order. If that
succeeds it is the answer; if it fails, a row the caller may see is why, and they are told.

*Not always in that order:* a condition inside `CASE` uses no index.
*Not a list of what can fail:* PostgreSQL, its extensions and a project's own operators
decide that, and one left out would be a leak.
*Not one general error for all:* that there was an error is what tells.

**The planner is kept from it too.** To estimate a pattern PostgreSQL tries it on values
it has sampled of the column, hidden ones included, so even a statement that reads no row
could tell. In the second form a composed role's columns are expressions, which have no
such sample.

**So is an index on a distance.** Reading what is nearest, PostgreSQL measures each row
before it tries any condition on it, so sorting by the distance from an impossible point
told whether a hidden row was in an area. In the second form the sort cannot use the index.

**A write is asked again whole.** Its transaction was undone, so nothing happens twice. One
that calls a command written in Zig is not, since a command may have done more than write.

**Only errors about a value count:** SQLSTATE classes 21, 22, 38, 39 and `XX`, and for a
read `P0`. A timeout, a lock or a lost connection is no reason to ask again.

**A negative distance matches nothing.** PostGIS fails on it; nothing is nearer than here.

## Limits

- Time still tells a little: a condition may be tried on hidden rows, and one that fails is
  asked twice. Any filter in a database has this.
- SQL the application wrote is trusted: a function that reads what a role may not see can
  tell of it, and so can its errors. A command's own queries are its own.
- A query that fails costs up to twice as much, within the same time limit.

## Tests

| What | Where |
|---|---|
| Two databases alike in what a role sees and different in all else give the same answers: thousands of random queries for three roles, and random writes, which leave hidden rows as they were | `test/permission/hidden_e2e.py` |
| Conditions that fail, tried on each row by its key, on a column's sampled values, in sorts, on indexes, and in writes | `test/permission/hidden_e2e.py` |
| The same for tenants that share tables, against a database of each tenant's own | `test/cli/shared_rows_e2e.py` |
| A sort by distance alone is asked again without its index | `src/sql_gen/render.zig` |

Each protection was taken out in turn, and a test failed each time: the second try of a
read and of a write, the order in it, the barrier around a composed role's rows, the
columns without a sample, and the sort without an index.
