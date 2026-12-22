# 0033: Members from the application's table

## Context

The standard requires current membership for every signed request. The
ready-made server read members from its manifest at start, so an application
with open sign-up, as both pilots have, would refuse everyone who registered
afterwards. Listing users in a file and restarting is not an operation; asking
every such application to compose its own server is not a migration path.

## Decision

The manifest may carry `registered`: an issuer, a table, a column and roles. A
verified subject of that issuer with a row there is a member of the served
tenant in those roles. The table is read on every request and nothing is cached,
so membership is current. `members` decides for whoever it names, which keeps
suspension. Database isolation only: one table says who is in, not which tenant.
It is off unless written, grants nothing to a role it does not name, and a table
the server cannot read stops startup.

## Consequences

Each such request costs one indexed lookup on a pooled connection before the
request is read. Whoever can insert into the table can admit a subject the
issuer signs, so writes to it need the same care as any grant. An application
needing tenants per user still supplies a `Directory`.
