# 0048: Public tenants are named by the visitor and listed by the application

Status: accepted and implemented for G3.09.

## Context

A server that holds one tenant serves its unauthenticated role in that tenant
([0032](0032-declared-names-and-public-roles-in-a-tenant.md)). Where tenants share
tables it refused to start with such a role, since a visitor has no signed tenant.
A shop with a public front for each customer could not be built so.

## Decision

**The visitor names the tenant, in `x-hasura-tenant-id`.** What the role may read is
public in that tenant, so whoever names it learns nothing they could not have by
visiting. A server behind host names has its proxy set the header.

**The application says which tenants are public**, with a table or view and its
column in the manifest. Without that, every tenant would be open as soon as the role
was set, and a visitor could spend a new rate limit and a new cache entry with each
name they invent. The table is asked on each request, as the members' is.

**The tenant's id is the column's own text**, not the caller's spelling, so limits,
cached answers and events know one tenant by one name.

**A caller who shows any other credential is not a visitor.** A role, the admin
secret or a bad token is refused as before, and the header chooses nothing for
someone who is signed in.

A missing, repeated, unknown or closed tenant is one answer, 403 `tenant_denied`.
An embedded host may supply `Tenancy.public_directory` in place of the table.

## Not done

A map from host names to tenants in the manifest. Proxies do it, and a server that
trusted `Host` would need them to be right about it too.

## Tests

`test/cli/shared_rows_e2e.py`: a visitor's reads in two tenants are those of a server
that holds that tenant alone; an insert is the named tenant's; subscriptions, REST and
the CORS preflight; nine ways of asking wrongly, and a repeated header; a member who
sends another tenant's name stays in their own; a tenant taken off the list is
refused at the next request; a table that is missing stops the start.
