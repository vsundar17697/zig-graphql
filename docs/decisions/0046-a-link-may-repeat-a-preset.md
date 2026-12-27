# 0046: A link may repeat what the role presets

Status: accepted and implemented for G5.06.

## Context

An insert through a relationship copies the parent's key to the child. Where
tenants share tables, that key holds the tenant, which the server also sets on
every row. The two met and the insert was refused with `LinkedColumnAssigned`, so
no order could be written with its lines. The same happened to a column a role
presets from a claim. The test for shared tenants missed it: it compared each
answer with a server of the tenant's own, and both failed alike.

## Decision

**A link may set a column that is preset, to the same value.** Values are compared
as the text they are sent as, and a UUID in either case.

**To another value, the insert is refused and nothing is written.** The preset is
the role's rule, so the link may not win. Hasura v2 lets the preset win, and
writes a child that is not its parent's.

A caller who gives a linked column a value is refused as before, before anything
runs.

## Tests

- `test/cli/shared_rows_e2e.py`: a parent with children and a child with its
  parent, in three tenants, as in a database of their own. The test now also names
  the only writes that may fail.
- `test/mutation/mutation_compare.py`: both directions with a preset in the link
  answer as Hasura v2 does; a link against the preset is refused.
- A unit test in `src/executor/mutation.zig` for how two values compare.
- `test/perf/large.py` writes an order with its lines, and found this.
