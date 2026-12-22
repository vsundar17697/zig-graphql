# Project standard

**One production contract.** New projects and migrated projects pass the same checks. Hasura v2 supplies feature requirements and test cases. The importer owns all translation. The server only accepts a validated project revision.

## What you provide

| Input | Who supplies it | Engine behavior |
|---|---|---|
| Isolation | Project creator chooses database, schema or shared rows once. | Lock to project ID. Derive migration targets. Reject changes, including restore and reinitialization. |
| Domain | App owns logical resource names, business operations, exposure and explicit grants. | Derive public names, types, documentation, validation and policy plans from one declaration. Undeclared access is denied. |
| Deployment | Operator supplies target and identity bindings, secret references and resource capacity. | Verify bindings before readiness. Derive bounded budgets from capacity. Fail on missing trust inputs. Local fixtures cannot activate in production. |
| Runtime rules | Shipped with the engine. No per-project switches. | Enforce tenant scope, transactions, redaction, limits, API conventions and migration safety through CLI, console, library and server. |

**Configuration budget.** One irreversible setup choice. Zero compatibility flags. Zero duplicate settings for different transports. Add a setting only for a real deployment need that existing inputs cannot express. Document its owner and test its bounds. Reject unknown keys and conflicting sources. Show effective values and origins with secrets removed.

## Rules enforced at publication

| Area | Single convention | Rejection example |
|---|---|---|
| Names | Logical resource IDs are independent of storage. GraphQL uses lowerCamelCase fields and PascalCase types. REST uses lowercase plural resource paths under /api/v1. Declare domain names once. | Derived collision or physical tenant prefix. Resolve in the logical model before publishing. |
| Interfaces | /v1/graphql for GraphQL over HTTP. One REST contract. Explicitly bind the operations each app exposes. Generate role schemas and OpenAPI together. | Legacy path alias, duplicate binding, wildcard publication or a second naming dialect. |
| Identity | Verify identity, membership and placement before tenant access. Validate grants on reads, filters, relationships, writes and returned fields. | Caller-provided database, implicit administrator, unscoped lookup or unproven membership. |
| Correctness | Preflight every root. One transaction owner per atomic group. Bound work, redact diagnostics and make command replay safe. | Unbounded request, disabled checks, uncertain commit retried or access through an alternate adapter. |
| Evolution | The compiler stamps the standard revision. Pin it in the release manifest. Revalidate on upgrade. Breaking changes require a generated diff, client tests and a release plan. | Serving an old standard by flag, applying a stale plan or rolling back to a release that violates current isolation. |

**Enforcement boundary.** The compiler rejects invalid declarations. Activation verifies the revision, bindings and standard again. The runtime checks each request. Custom Zig code is trusted and can access process resources. Keep private driver imports out of app modules in CI. Isolate untrusted code.

## One-time migration

| Step | Output | Stop condition |
|---|---|---|
| 1 · Inventory | Read source metadata, catalog, applied SQL history, client documents, REST routes, jobs, identity mappings and admin automation. Record source digests. | Missing evidence, unknown input or incomplete client inventory. Report gaps without touching the source. |
| 2 · Translate | Emit a standalone project, client edits, role diffs, new persisted hashes and a redacted report. Classify each item as retained, rewritten, blocked or retired. | Ambiguous names, uncertain tenant ownership, unsupported logic or an unaccounted item. Retirement needs evidence that the dependency is gone or served independently. Flag subscriptions, streaming and analytical sources by path. |
| 3 · Rehearse | Run the importer twice in isolation. Compare digests. Test migrated clients on a disposable copy using authorized and denied sessions. Verify visible data, errors, writes and events. | Grant expansion, unexplained difference, duplicate DDL, hidden dependency on source files or an untested client. |
| 4 · Cut over | Recheck digests. Fence the old writer and event consumers. Reconcile final data and pending effects. Promote the tested project and client release together. | Source drift, competing writers, missing backup or unresolved commit. Keep clients on the source until safe. |
| 5 · Close | Archive the report and receipt. Rebuild, deploy and restore without the importer, old metadata or source server. Future changes use ordinary project migrations. | Legacy parsing, alternate names, old routes or compatibility flags required at runtime. |

**Failure recovery.** Before new writes, restore the previous client and service together after fencing the candidate. After writes, reconcile data and effects before switching back or fix forward. Never replay adopted SQL history. A failed migration never enables a permissive runtime.

## Example conversion

| Source dependency | Migration output | Acceptance |
|---|---|---|
| sales_orders and insert_sales_orders_one | orders and insertOrder. Rewrite operation documents, input types, fragments, generated clients and persisted hashes. | Same authorized rows and write effects. Keep source names in the migration report only. |
| GET /api/rest/orders | GET /api/v1/orders with typed parameters, resource JSON and HTTP problem responses. | Client handles the new response and errors. Old route absent. |
| Relay node lookup and connections | Refetch by global ID and use cursor pages. Regenerate clients and invalidate incompatible cached IDs and cursors. | Verify refetch, both directions, hidden objects and reconnect. No Relay server mode. |
| Wildcard grants or per-tenant roots | Enumerate reviewed grants and bind trusted memberships. Resolve conflicts explicitly. | Adding a column alone exposes nothing. A tenant-specific grant never widens to another tenant. |
