# Tenant routing

**Core contract.** Choose one isolation model at project creation. Lock it permanently. The model determines migration targets. Verified membership selects the tenant within that model. Public API names stay independent of storage.

## Setup and migration targets

| Project model | Schema migrations | Onboard a tenant |
|---|---|---|
| Database per tenant | Apply once per tenant database. Use a dedicated connection, lock and ledger per target. | Register a provisioned DB. Verify ownership. Replay history or verify a baseline, then run scoped seeds. |
| Schema per tenant | Apply once per tenant schema with qualified identifiers and a separate ledger per schema. Run explicitly database-wide prerequisites once per database. | Register a unique schema. Validate grants and name mapping. Catch up its history and run scoped seeds. |
| Shared rows | Apply DDL once per shared database. Verify tenant columns, scoped keys and policies. Separate shared backfills from explicitly tenant-scoped jobs. | Add membership and tenant-scoped data. No table creation or per-tenant DDL replay. |

**Lock before first use.** Require an explicit choice even with one tenant. Atomically persist project ID and model in an immutable control record. Bind manifests, directory entries, backups and ledgers to it. Repeated setup with the same values is idempotent. Reject conflicts before DDL or tenant access. No override through metadata, CLI, environment, restore, downgrade, handler or admin API.

**No mixed placements.** All tenant sources inherit the project model. Failover and credential rotation must preserve target identity and isolation. Another model requires a distinct project and explicit data migration. No in-place conversion.

## Migration execution

| Step | Rule | Failure rehearsal |
|---|---|---|
| Plan | Pin project, model, logical source, target inventory revision, migration IDs and checksums. Derive the target list from the locked model. Show impact and exclusions before apply. | Reject changed model, duplicate targets, stale plans and imported SQL of unknown scope. No blind search-and-replace of schema names. |
| Apply | Bound parallelism. Lock each target. Record target identity, version, checksum and outcome. Commit transactional SQL and its ledger together. Track nontransactional steps separately. | Two runners converge. A crash between targets resumes only missing work. Inspect uncertain nontransactional outcomes before retry. No fleet-wide atomicity claim. |
| Publish | Verify target fingerprints and grants. Admit only compatible bindings. New tenants catch up to the active revision before serving. Use expand, backfill, switch and contract for breaking changes. | A failed tenant stays isolated. For a shared target, hold all dependent tenants on a compatible revision or block them together. Reconcile tenants added during rollout. |
| Recover | Roll back a compatible application revision without changing isolation. Restore a verified backup or apply a corrective migration for incompatible data changes. | Test partial rollout, checksum mismatch, restored ledger, old binary and model mismatch. Reject any target whose identity cannot be proven. |

## Same API, different storage

| Request | Project contract | Before migration |
|---|---|---|
| Read | query { orders { id } } | query { sales_orders { id } } |
| Write | mutation { insertOrder(input: {sku: "A"}) { id } } | mutation { insert_sales_orders_one(object: {sku: "A"}) { id } } |
| REST | GET /api/v1/orders | GET /api/rest/orders |
| Logical target | commerce.orders | commerce.orders |

Example source with a sales schema. Only the project contract is served. The importer rewrites affected client documents once. Switching tenants leaves the request unchanged.

## Verified session to execution

| Stage | Contract | Reject before tenant checkout |
|---|---|---|
| Authenticate | Verify JWT signature, issuer, audience, expiry and role or trust an authenticated webhook. Map a configured claim such as x-hasura-tenant-id to a canonical tenant ID scoped by project and issuer. | Missing, ambiguous, expired or conflicting identity. Never trust a raw tenant header, operation variable or host name. |
| Authorize membership | Require current membership for the subject, tenant and role. Support an authorized selection from several memberships. Pin one tenant per request or batch. | Suspended membership, invalid selection or stale authority. A privileged application request still needs a tenant. No default fallback. |
| Resolve | Look up project, tenant and logical source in a versioned directory. Pin the active binding set, policy revision, catalog fingerprint and routing epoch. | Unknown, unready, disabled, incompatible or unavailable binding. No cross-tenant retry. |
| Plan | Resolve roots and types using the selected role schema. Apply grants, row scope, write presets, limits and consistency requirements to all reachable data. | Missing grant, unmapped dependency, mixed tenant roots or an atomic group spanning independent databases. |
| Lower | Bind logical resources to validated catalog identifiers. Select the approved endpoint, credentials and pool. Pass values as typed parameters. Recheck the write fence before effects. | Stale epoch, unavailable primary or changed physical layout. Never substitute claims into SQL identifiers, DSNs or search paths. |

**Core interface.** A trusted resolver accepts a verified session, logical source IDs and pinned project revision. It returns immutable, opaque binding handles with a validity deadline. Only the adapter can dereference secrets. The engine checks membership, revision and allowed targets even for an app-supplied resolver. No raw connection override in an application call.

## Independent project examples

| Placement | Example for commerce.orders | Isolation requirement |
|---|---|---|
| Database per tenant | North → db_n.public.orders, South → db_s.public.orders | Separate destination and credentials per binding. Route before pool checkout. |
| Schema per tenant | North → shared.north.orders, South → shared.south.orders | Compile qualified identifiers for tables, types, functions and joins. Restrict database privileges and search path. Audit stored SQL dependencies. |
| Shared rows | Both → shared.public.orders with tenant_id | Add a mandatory tenant predicate to every scan and write. Preset tenant_id. Check final rows. Scope foreign keys, uniqueness and conflicts by tenant. Validate optional RLS with a least-privileged role. |

PostgreSQL connections select one database. Use [qualified schemas](https://www.postgresql.org/docs/16/ddl-schemas.html) and test [row security](https://www.postgresql.org/docs/16/ddl-rowsecurity.html) separately. A schema alone offers no protection from an overprivileged role.

## Migration and provisioning

| Concern | Rule | Proof |
|---|---|---|
| Public schema | Generate public fields from logical IDs. Convert source namespaces, aliases, types and relationships during import. | Regenerate role SDL, operation documents and persisted hashes. Test the new client against the same business outcomes. |
| Legacy tenant names | Translate each tenant-specific grant into verified membership and a scoped operation. | Block any ambiguous mapping or wider access. Old roots must disappear from introspection. |
| Versioned directory | Membership maps project, issuer and subject to tenant roles. Within the locked model a placement maps project, tenant and source to target reference, namespace map, contract version, epoch and state. Store secret references only. | Reject duplicate active assignments. Audit provisioning and compare-and-swap updates. Allow a pinned local manifest or a managed directory behind one interface. |
| Schema drift | Validate mapped columns, types, constraints, relationships, functions and policies against one logical contract per version. Share compiled schemas across matching placements. | Quarantine incompatible targets. Roll out migrations by cohort. Ignore unexposed extra columns. A divergent API needs an explicit contract version. |
| v2 routing import | Translate supported connection sets and session rules into bounded choices within the tenant’s allowed destinations. Discard source templates after validation. | Report admin defaults, arbitrary templates or header-based overrides that violate isolation. Require explicit migration. |

Hasura v2 supports [custom roots](https://hasura.io/docs/2.0/schema/postgres/custom-field-names/) and [dynamic connection routing](https://hasura.io/docs/2.0/databases/database-config/dynamic-db-connection/). Translate these inputs once during migration. Here the tenant boundary applies before replica selection, across every edition and transport.

## Isolation under load

| State | Required invariant | Failure rehearsal |
|---|---|---|
| Pools and plans | Share only logical templates with identical contract and policy shape. Partition physical plans by target, schema map, revision and epoch. Pool by endpoint, database, credential version and isolation context. Bound total connections and evict idle pools. | Alternate tenants with identical keys on warm plans. Cancel mid-transaction. Reset all session state or discard. No idle pool per tenant at startup. |
| Private state | Scope results, replay receipts, validators, cursors and IDs by logical tenant. Include visibility, revision and placement epoch in result caches. Preserve logical IDs and committed receipts across failover. | Replay another tenant’s ID, key and cursor. Identical subjects under different issuers remain isolated. Recheck current grants before replay. |
| Transactional effects | Persist tenant and origin with each intent. Recheck destination and authorization on retry. | Revoke access or fail over during dispatch. Fence old workers. Never retarget queued effects silently. |
| Failover | Pause writes. Fence the old primary, drain work and reconcile uncertain commits. Verify target identity and ledger before admitting a replacement primary at a newer epoch. | A stale replica cannot write. A replacement using another isolation model never becomes ready. |
| Availability | Use bounded leases for membership and placement. Fail closed on expiry or uncertain write authority. Audit logical target, epoch and outcome in restricted logs. Keep tenant IDs out of metric labels. | Partition the directory. Exhaust one tenant’s budget. Verify no fallback and continued progress for unaffected tenants with valid bindings. |

**Outside this boundary.** Streaming data, analytics, OLAP queries, distributed atomic commits and automatic database provisioning. A deployment may provide a separate, explicitly authorized reporting service. Existing multi-source operations within one tenant retain their documented transaction boundaries.
