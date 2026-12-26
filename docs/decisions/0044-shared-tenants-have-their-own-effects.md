# 0044: Events and calls of tenants that share tables are named by the row and the caller

Status: accepted and implemented, 26 December 2026. It completes
[0037](0037-tenants-may-share-tables.md) and extends
[0023](0023-effects-keep-their-tenant.md), whose queue knew only the tenant of a
schema or a database.

## Decisions

**An event's tenant is read from its row, in the trigger.** Not from the writer's
session, since SQL of the application's own writes rows too, and not from the
payload, which may leave the column out. An insert and an update give the new
row's tenant, a delete the old one's. A table every tenant reads gives none.

**The triggers are generated from the same `tenancy.json`,** with `--tenancy`. A
server that finds triggers made without it does not start (`EventTriggerStale`).

**An asynchronous call keeps its caller's tenant,** beside the session. Reading
one back asks for the same tenant, role and session, so a person in two tenants
sees each call in its own.

**The worker names each tenant from what is stored,** in `x-pggql-tenant`, since
one server sends for all.

**One placement fences every tenant.** The database is asked at each claim whether
this server is still the one in charge, as for a tenant of its own. Running setup
again ends nobody's events: tenants are not listed, so none is missing.

**A control schema of an earlier release is refused.** It would overwrite the
row's tenant with nothing. `pg-gql setup` renews it.

**The operator says whose.** Events are shown with their tenant and can be listed
and pruned by it; one made by hand for a shared table must name one.

## Limits

- One queue for each trigger, oldest first: a tenant that writes very many rows
  at once delays the others' events. Taking turns by tenant is left until
  somebody needs it.
- An event made by hand for a tenant that does not exist is sent: the server has
  no list of tenants.

## Tests

`test/event/shared_effects_e2e.py`: two tenants write rows of the same key,
through the server and by SQL, with a payload that leaves out the tenant. Every
event and call must carry the right name. It then moves a row between tenants,
asks for calls as one person in both, forges the header, acts as the operator,
runs setup while events wait, fails over, and starts on old triggers and an old
control schema. Eight changes, each taking one of these protections out, made it
fail.
