# 0025: Cached answers are asked for, keyed by everything, and bounded

Status: accepted and implemented for G6.03.

## Context

B5 asks for result caching with a TTL and refresh and for caching an
authentication hook's answer, where a change of role or revision can never
reuse a private result.

## Decisions

**Results are cached only where a query says so**, with v2's `@cached(ttl:,
refresh:)`: 1 to 300 seconds, 60 by default, written literally. Only queries
answered by the database alone: not those reaching a remote schema or join, and
not REST endpoints. Only answers without errors.

**The key is everything that could change the answer**: the compiled role, every
session variable, the tenant, the document, the operation name and the
variables.

**Each revision has its own cache**, dropped with it, so a changed permission
takes effect at activation and nothing needs invalidating.

**A hook's answer is reused only for the `max-age` it gives**, up to an hour, and
never with `no-store` or `no-cache`. The key is every header the hook would see,
except `traceparent`, `tracestate` and `x-request-id`. Refusals are not kept.

**Each replica keeps its own**, 16 MiB of each, with no value over 1 MiB. Time
bounds what another replica may serve, so no shared store is needed. One may be
attached since [0039](0039-a-shared-cache-is-optional.md).

## Limits

A write does not invalidate: a cached answer may be as old as its TTL, as may
one changed by a grant or policy made in the database itself. A hook that
revokes a session is believed only once the age it gave has passed. There is no
cache of plans or templates.
