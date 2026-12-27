# 0047: One plan for tenants of all sizes, unless told otherwise

Status: accepted for G5.06.

## Context

The engine prepares a statement that repeats ([0043](0043-repeated-writes-are-prepared.md)).
From its sixth run PostgreSQL may keep one plan for any values. Where tenants share
tables, that plan is made for a tenant of average size. In `test/perf/large.py`, with
2 million orders and one tenant holding a tenth of them, "the newest 20 that a rule
through another table allows" read 13,413 blocks for the large tenant and SQL by hand
1,543: 16 ms against 2.4. At 20 million orders the shared plan was the right one, so
the size at which this happens is not one to predict.

## Decision

**PostgreSQL keeps choosing, and the guide says when to stop it.**
`plan_cache_mode = force_custom_plan` on the server's role plans each statement for
its own tenant. It cured the case above.

It is not the default for shared tenants. Planning cost the ten reads measured up
to 0.6 ms each, about a third of an answer, and tenants of similar size gain
nothing. The setting is PostgreSQL's own, needs no restart of the database, and an
operator can set it for one role; the engine setting it would override them.

## Tests

`test/perf/large.py` (`--plans` picks the mode) counts the blocks of ten reads,
three writes and 30 pages by cursor for a small and a large tenant, after the runs
that make PostgreSQL settle on a plan. Over twice the SQL by hand, and 60 blocks,
fails. `performance.yml` runs it at 2 million orders with a plan for each tenant on
each change to the source; the full 20 million is run by hand.
