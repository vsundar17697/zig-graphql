# 0023: An effect keeps its tenant, and is sent only from where it is placed

Status: accepted and implemented for G5.06.

## Context

[Tenant routing](../production/tenancy.md) requires that tenant and origin are
persisted with each intent and rechecked on retry, that old workers are fenced,
and that queued effects are never silently retargeted. A server checked its
placement epoch against its own manifest only, which a stale server passes.

Events and asynchronous action calls are the effects that outlive their request;
synchronous actions and joins end with the request that was pinned.

## Decisions

**Setup records placements.** `pg-gql setup` writes each tenant of a database,
with its epoch and state, to `pggql_control.placement`. An epoch never goes
back (`StalePlacement`).

**An event is stamped as it is written** with the tenant placed in its schema.
Its origin is the writer's `hasura.user`, or none for a write from outside.

**The database is asked at every claim.** A tenant's instance claims, recovers,
shows, redelivers, invokes and prunes only its own tenant's events, and only
while the database places that tenant at the instance's epoch and ready. After
a failover, running setup with the new epoch stops older instances.

**An action call is stored the same way**, with its schema and tenant, and only
if the database places the tenant there as it is stored. Sending, recovering and
reading it are asked of the database alike, and row security covers it.

**Removal ends what was queued.** Running setup without a tenant, or with its
schema given to another, moves its unsent events to `error`. A disabled
tenant's events wait.

**Calls name the tenant.** Under tenancy every call to a webhook, action
handler or remote service carries `x-pggql-tenant`, set by the server. Client
`x-hasura-*` headers are not forwarded. A client's `x-pggql-tenant` is never
forwarded, with tenancy or without.

**A tenant's role sees its own schema's events**, by row security on whether
it may use the schema.

**Destinations come from the active revision**, so a changed `url` applies to
what is still queued. Each attempt records where it went.

## Limits

Run setup after every change of tenants or epochs, before starting the new
instance: it delivers nothing until then. A write on an old primary that setup
cannot reach is outside this: fencing it is the failover's job.
