# Tenants

Set `Config.tenancy`, or `PG_GQL_TENANCY_PATH` to a manifest, to require a
member of one tenant for every application request. JWT is required, and the
token needs `sub`. `x-hasura-tenant-id` in the signed Hasura claims selects a
membership; request headers never do for a caller who is signed in. The directory is asked before the request
is read or a connection is taken. Admin-secret callers are refused, as are
`/query` and `/mutation` on the management listener. A caller with no
credentials is refused too, unless the operator set `PG_GQL_UNAUTHORIZED_ROLE`:
then it is that role in the one tenant this server holds (or, where they
[share tables](#tenants-that-share-tables), a public one it names), and nothing it sends
(a role, a user, the admin secret, a bad token) widens that. Commands read
`Context.tenant`, and row policies can filter on the claim.

```json
{"project":"shop","isolation":"database","serves":"north",
 "tenants":[{"id":"north","target":"db-north","epoch":1}],
 "members":[{"issuer":"https://id.example","subject":"ann","tenant":"north","roles":["member"]}]}
```

An application with open sign-up names its own user table instead of listing
people. With a database per tenant only:

```json
"registered":{"issuer":"https://id.example","table":"public.user","column":"id","roles":["user"]}
```

A token from that issuer whose `sub` is in the column is a member of the served
tenant, in those roles only. The table is asked on every request, so a new row
counts at once and a deleted one stops at once. `members` still decides for
everyone it lists, so a suspension there holds. Startup fails if the server
cannot read the column. Keep the table out of reach of roles that could add rows
for someone else. A release from before this field refuses a manifest that has it:
drop it to go back to one. A host that pins sessions itself supplies a `Directory`; this
rule is the ready-made server's.

A server serves one tenant, the manifest's `serves`. To serve another tenant,
run another server, or another `server.Server`. Where [tenants share
tables](#tenants-that-share-tables), one server serves them all.

With a schema per tenant, the metadata names tables without a schema and each
tenant says where they are:

```json
{"project":"shop","isolation":"schema","serves":"north","contract":"<digest>",
 "tenants":[{"id":"north","target":"db","epoch":1,"schema":"north"},
            {"id":"south","target":"db","epoch":1,"schema":"south"}],
 "members":[{"issuer":"https://id.example","subject":"ann","tenant":"north","roles":["seller"]}]}
```

Every tenant publishes the same names. Check them all, and get the digest to
pin, with:

```bash
pg-gql tenants metadata.json catalog.json tenancy.json
```

With `contract` set, a server whose tenant differs in types, keys or
relationships does not start, and cannot activate metadata that changes the
contract.

Each tenant has an `epoch`. To move a tenant or replace its primary, raise it,
run `pg-gql setup`, then start the new server. Setup waits for writes under way;
after it, a server still at the old epoch writes nothing (`tenant-unavailable`).

## Tenants that share tables

One server for every tenant, and a column that says whose each row is:

```json
{"project":"shop","isolation":"shared",
 "shared":{"target":"db","epoch":1,"column":"tenant_id",
           "columns":{"organization":"id"},"global":["country"]},
 "registered":{"issuer":"https://id.example","table":"membership","column":"user_id",
               "tenant":"tenant_id","role":"role","roles":["member","manager"]}}
```

- `column` is the column's name in the database. `columns` names the tables that
  call it something else, and `global` those every tenant may read and none may
  write. A table outside `public` is written `schema.table`.
- `registered` is as above, with the column that names the member's tenant and,
  if there is one, the column that holds their role there. The table is asked on
  every request, so a new tenant needs no restart.
- `"signed":{"issuer":"…","roles":[…]}` takes the issuer's signed
  `x-hasura-tenant-id` as membership instead, until the token expires. `members`
  may list people by hand, and decides for everyone it lists.
- Somebody in several tenants says which with a token that carries
  `x-hasura-tenant-id`; without it they are refused.

Roles say nothing of tenants. The engine adds the tenant to every read, total,
relationship, rule, update and delete, and sets the column on insert. Nobody can
write it: it is left out of what a role may insert or update, even if granted.
Rate limits, cached answers, cursors and subscriptions are each tenant's own.

The server does not start on what it cannot hold to a tenant:

| Refusal | Do |
|---|---|
| `TableWithoutTenant`, `UnknownTenantTable` | Name the column in `columns`, or list the table in `global`; correct the name |
| `GlobalTableWritten` | Drop the write grant; change such tables with a migration |
| `TenantPreset` | Drop the preset of the tenant column |
| `TenantNativeQuery` | Track a view that has the tenant column |
| `FunctionWithoutSession` | Give the function a `session_argument` and filter by its `x-hasura-tenant-id` |
| `EventTriggerStale` | Generate the triggers with `--tenancy tenancy.json`, and migrate |
| `AnonymousRoleNeedsTenant` | Say which tenants are `public`, or unset `PG_GQL_UNAUTHORIZED_ROLE` |
| `PublicTenantsUnreadable` | Correct the table or column of `public`, or grant `SELECT` on it |

**Callers who are not signed in**, such as a shop's visitors, are served as
`PG_GQL_UNAUTHORIZED_ROLE` in the tenants you call public:

```json
"public":{"table":"open_shop","column":"id"}
```

They name one in the `x-hasura-tenant-id` header, or in the headers of a
subscription's first message. Where each tenant has a host name of its own, have
your proxy set it. The table is asked on every request, so a view chooses who is
public and a row removed closes that tenant at once. Any other name, or none, is
answered 403 `tenant_denied`. Anybody may name any public tenant, so give the role
only what everyone may see. The header chooses nothing for a caller who is signed
in ([0048](../decisions/0048-public-tenants-are-named-by-the-visitor.md)).

**Events and asynchronous actions** go out under the name of their tenant, in
`x-pggql-tenant`. An event's is read from its row by the trigger, whoever wrote
it, so generate the triggers with the same declaration:

```bash
zig-out/bin/pg-gql event-triggers project/metadata.json catalog.json migrations 0002_events --tenancy tenancy.json
```

A row given to another tenant sends its new one's name, and an event of a
`global` table none. All tenants wait in one queue, oldest first and eight at a
time for each trigger, so a tenant that writes very many rows at once delays the
others' events. On the management listener `GET /events` takes `&tenant=`, `prune`
takes `"tenant"` to clear one away, and `invoke` must be given one
([0044](../decisions/0044-shared-tenants-have-their-own-effects.md)).

Yours to look after, since the server cannot see it:

- **Your own SQL.** What a function returns as rows of a tracked table is held to
  the tenant. What it reads elsewhere, computed fields of one value and typed
  commands are not: filter them by the tenant.
- **Keys.** Put the tenant column in unique and foreign keys. Without it a
  conflict tells one tenant that another's value exists, and a cascade can delete
  another's rows. Relationships that leave it out are named in a warning at start.
- **Indexes.** Every read filters by the tenant, so start indexes with that column.
- **One tenant far larger than the rest.** PostgreSQL soon keeps one plan for a
  repeated statement, made for a tenant of average size. For a tenant 200 times
  that, one read in ten measured took 16 ms where a plan of its own takes 2.4. With
  tenants that uneven, run `ALTER ROLE <the server's> SET plan_cache_mode =
  force_custom_plan`. It costs each statement a planning, up to 0.6 ms there
  ([0047](../decisions/0047-one-plan-for-tenants-of-all-sizes.md)).

Why it is built so: [0037](../decisions/0037-tenants-may-share-tables.md).

## Settings

Deployment comes from `PG_GQL_*` variables. The prefix is reserved: a name the
server does not know stops it, as do two sources for the same thing (tracked
tables and metadata, or `Config.tenancy` and `PG_GQL_TENANCY_PATH`). No setting
turns a check off.

An embedded host calls `engine.tenancy.pin` and sets
`project.model.requires_tenant`; C uses `pg_gql_require_tenancy`. A manifest is
read once at start; supply `engine.tenancy.Directory` for live membership.
Application routes are not covered: their handlers authenticate themselves.
