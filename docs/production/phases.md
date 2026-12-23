# Phase plan

[Overview](../../view.html) · [Workflow horizon](horizon.md) · [Project standard](standards.md) · [Evidence](review.md) · [API design](api.md) · [Tenancy](tenancy.md) · [Contract IDs](parity.md) · [Release rules](delivery.md)

Snapshot 2026-12-13 · Zig 0.17.1 · Hasura v2.50.3 · PostgreSQL 16

Status tracks evidence against each acceptance test. Partial means some proof exists. Next marks the immediate queue. P0 blocks production. Gate closure requires every row verified, exit proof recorded, dependencies closed and rollback rehearsed.

## G0 · Baseline
Owner — Maintainers · Depends — None · Status — Current

Reproduce the build and pin client behavior.

| ID | State | Feature | Acceptance | Edge cases |
|---|---|---|---|---|
| G0.01 | Verified | Zig toolchain | Manifest-only builds pass 205 tests on macOS and Linux ARM64. | Missing private runner, libpq include paths, clean cache. |
| G0.02 | Verified | PostgreSQL fixture | 56 tests pass on disposable PG16. Snapshot export and restart pass. | Connection loss, statement timeout, trigger rollback. |
| G0.03 | Verified | Hasura comparison | Replay seven reads and schema probes. Record three matches and four differences. | Aggregate shorthand, update-many, missing field, subscription root. |
| G0.04 | Verified | Clean checkout | Fresh clone passes build, console, C link, TLS 1.2 and 1.3 on CI. | Untracked sources, missing assets, Linux x86-64. |
| G0.05 | Verified | Differential replay | Pin images, SQL, sessions and flags. CI fails on new schema, status or data drift. | Unordered rows, generated IDs, coercion status warning. |
| G0.06 | Verified | Pilot corpus | Recreate Todo and UW Flow. Save role schemas, original operations and final rows. | Populated migrations, hidden fields, synthetic identities. |
| G0.07 | Verified | App ownership contract | Review the public packages, feature installation and reservation example against a downstream app layout. | Name collision, private engine import, missing handler. |
| G0.08 | Partial | Performance baseline | Record CPU, RSS, DB calls and p50/p95/p99 for raw SQL, v2 and Zig. | Cold cache, hot tenant, large JSON, uneven joins. |
| G0.09 | Verified | Client inventory | Inventory URLs, saved requests and role schemas. Capture v2 REST success and failure fixtures. Flag Relay dependencies and unknown coverage. | Dynamic URLs, missing traffic, undocumented client, admin-only export. |
| G0.10 | Verified | Tenant corpus | Freeze stable and v2 names, roles, requests and expected rows for two tenants with overlapping keys. | Prefixed mutation, namespace, alias, custom input type, missing tenant. |

Exit — Reproduce all fixtures from a clean checkout. Publish known differences and benchmark inputs.

## G1 · Shared engine
Owner — Runtime and policy · Depends — G0 · Status — Planned

App-owned Zig executable. One planner for built-in and custom operations.

| ID | State | Feature | Acceptance | Edge cases |
|---|---|---|---|---|
| G1.01 | Verified | Safe startup | Refuse unconfigured production auth. Isolate management, metrics and raw connector routes. Require verified remote DB TLS. | Empty secret, wrong host, anonymous role, wildcard CORS. |
| G1.02 | Verified | Session-bound planner | Same role, results and denials through HTTP, Zig and C. Invalid plans take zero leases. | Invalid sibling root, hidden sort key, caller-defined joins. |
| G1.03 | Verified | Transaction recovery | Preflight all roots. Discard uncertain leases. Never retry an unknown commit. | Rollback failure, disconnect at commit, output failure after commit. |
| G1.04 | Verified | End-to-end limits | Enforce parser, expansion, plan, row, byte, pool and time budgets. Next request succeeds. | Limit ±1, tiny nested input, large cell, late cancellation. |
| G1.05 | Verified | Redacted diagnostics | Correlate failures by trace and SQLSTATE. No fixture secrets in any output. | FK details, headers, HTTP 200 errors, exporter outage. |
| G1.06 | Verified | Allocator ownership | Zero leaked arenas and handles under failure injection at every allocation. | Mid-batch decode, C handle allocation, cancellation. |
| G1.07 | Verified | Deterministic simulator | Replay a recorded seed. After faults stop, all leases return or close. | Clock advance, duplicate completions, cancelled borrower. |
| G1.08 | Verified | Embedded API | External Zig and C programs run nested reads, filtered writes and denials. Publish ownership rules. | Two engines, concurrent callers, early host shutdown. |
| G1.09 | Verified | App composition | Build the stock server and a downstream Zig app from public packages. Add reserveSeat with no core patch or webhook. | Missing module, dependency cycle, schema collision. |
| G1.10 | Verified | Native commands | Run a custom command under the same policy, transaction and trace as generated CRUD. Unit-test rules without HTTP. | Direct write bypass, nested checkout, late failure, cancellation. |
| G1.11 | Verified | Feature lifecycle | Mount app routes and injectable services. Two app instances stay isolated. Unwind partial startup in reverse order. | Reserved route, initialization failure, shutdown mid-request. |
| G1.12 | Verified | Operation registry | Bind one typed operation to REST, GraphQL and Zig. Same policy, effects, budgets and trace context. Build a REST-only app. | No GraphQL listener, unbound handler, hidden write, unsafe GET. |
| G1.13 | Verified | Tenant resolver | Every adapter pins a verified tenant and placement epoch. Reject invalid membership before tenant checkout. Test a project with one tenant. | Spoofed header, ambiguous claim, suspended member, admin, unavailable directory. |

Exit — Build and test one in-process business feature. Close all five production blockers. Prove identical policy outcomes and resource recovery across adapters.

## G2 · Metadata
Owner — Project compiler · Depends — G1 · Status — Planned

Compile Hasura projects into immutable, reviewable revisions.

| ID | State | Feature | Acceptance | Edge cases |
|---|---|---|---|---|
| G2.01 | Verified | v2 import · C1 | Load JSON and split YAML. Classify every path. Block unsupported permissions and scheduled jobs. | Include cycles, unknown keys, env references, partial import. |
| G2.02 | Verified | Catalog and dependencies | Validate keys, relations and names. Untracked changes leave explicit grants unchanged. | Composite FK, duplicate alias, wildcard grants, missing type. |
| G2.03 | Verified | Reproducible bundles | Same inputs yield identical role SDL, policy and bundle hashes across hosts. | Map order, local OIDs, secret rotation, ordered mutations. |
| G2.04 | Verified | Revision activation | Stale apply conflicts. Invalid candidate leaves prior generation active. Bound old generations. | Concurrent publishers, slow reader, revoked role, drift. |
| G2.05 | Verified | Agent CLI · C3 | Describe, plan, test, apply, export and revert by revision. JSON diagnostics identify changed paths. | Repeated apply, stale page token, restricted caller. |
| G2.06 | Verified | Todo migration | Converted signed CRUD matches source effects for two users. New columns stay hidden until granted. | Owner spoof, empty filter, changed default, trigger rewrite. |
| G2.07 | Verified | Editable feature source | Scaffold an app, add a feature, edit it and upgrade the pinned engine without overwrites. | Reinstall, dirty files, incompatible descriptor. |
| G2.08 | Verified | Local development | One command runs migrations, seed and app with PostgreSQL. Discover and test custom operations by ID. | Fresh clone, repeat start, port conflict, stale fixture. |
| G2.09 | Verified | Route compiler | Translate source REST bindings once. Compile native paths, verbs, inputs and results. Show route and grant diffs before activation. | Ambiguous template, reserved path, missing collection, invalid coercion. |
| G2.10 | Verified | Name and placement maps | Convert v2 names to stable logical resources. Generate one role schema per role. Validate each physical mapping. Changing tenants leaves the client contract unchanged. | Duplicate root, wrong type, missing constraint, incompatible tenant, unsafe routing template. |
| G2.11 | Verified | Immutable isolation | Require one model at setup. Lock it to project identity. Derive migration targets and refuse any change before DDL. | Concurrent init, missing choice, import, environment override, admin edit, downgrade, restore. |
| G2.12 | Verified | Mandatory standard | A fresh project needs only isolation, domain declarations and deployment inputs. One validator for CLI, console, embedded and server activation. | Unknown key, flag override, duplicate config, weaker library defaults. |
| G2.13 | Verified | Standalone conversion | Generate a standard project, client patches and itemized report. Rebuild without the importer. Equivalent fresh and migrated projects have identical semantic hashes. | Wildcard grant, missing client, unsupported template, role expansion. |

Exit — Rehearse app upgrades. Import Todo twice, match digests, reject stale revisions and restore the old compatible bundle.

## G3 · PostgreSQL
Owner — APIs and PostgreSQL · Depends — G2 · Status — Planned

Ship REST and GraphQL on one PostgreSQL engine.

| ID | State | Feature | Acceptance | Edge cases |
|---|---|---|---|---|
| G3.01 | Verified | GraphQL HTTP · A1 | Verify /v1/graphql methods, batching, persisted queries, headers, errors and compression. Reject legacy aliases. | GET mutations, invalid media, partial batch, coercion status. |
| G3.02 | Verified | GraphQL semantics · A2 | Match role introspection, validation, directives, variables, fragments, paths and null propagation. | Omitted vs null, unused fragments, aliases, non-null root failure. |
| G3.03 | Verified | Schema generation · A3 | Match tables, views, enums, naming, manual relationships and composite keys. | Read-only views, schema collisions, nullable joins. |
| G3.04 | Verified | Query compiler · A4 | Match nested filters, ordering, distinct, search and aggregate results. DB calls independent of parent count. | Ties, empty aggregates, restricted targets, null ordering. |
| G3.05 | Verified | Mutation compiler · A5 | Match nested inserts, upserts, update-many, JSONB operators, deletes and returning. Compare final DB state. | Split insert/update checks, zero matches, default omission, last-root failure. |
| G3.06 | Verified | Scalar registry · A6 | Round-trip numeric, bigint, UUID, JSONB, arrays, enum, network, range, time and extension types. | DST, overflow, JS precision, null elements, missing PostGIS. |
| G3.07 | Verified | Database logic · A7 | Run UW Flow search, tracked functions, computed fields, native queries and logical models with grants. | Volatile functions, named arguments, validation timeout, changed output type. |
| G3.08 | Verified | Authentication · B1 | Verify JWT/JWK, webhook, anonymous and rotating admin identities across supported transports. | Unknown key, wrong audience, expired token, conflicting headers. |
| G3.09 | Verified | Role permissions · B2 | Independent grants, presets, inherited roles and row checks match across two tenants with least-privilege DB access. | Write-only role, masked columns, nested exists, RLS, upsert conflicts. |
| G3.10 | Verified | API controls · B3 | Enforce role allowlists, introspection policy, query cost, rate and batch limits. | Alias expansion, override precedence, stale operation hash. |
| G3.11 | Verified | Telemetry · B4 | Trace auth through SQL and response. Expose protected Prometheus metrics, OpenTelemetry, query tags and audit. | High cardinality, partial data, slow collector, dropped samples. |
| G3.12 | Verified | Migrations and seeds · C2 | Install fresh, adopt populated DB, upgrade and restore. Verify checksums and operations. | Nontransactional DDL, long locks, old binary, partial seed. |
| G3.13 | Verified | Native console · C3 | Explorer, data grid, SQL and policy edit produce the CLI digest. Test keyboard and narrow screens. | Composite paging, large integers, blank vs null, role switch. |
| G3.14 | Verified | Release rehearsal | Pass scoped replay, restore, overload and 24-hour soak. Record resource limits and incident owner. | Slow client, burst traffic, schema drift, DB outage. |
| G3.15 | Verified | App deployment | Race for one seat. One booking and intent. Roll back both on sibling failure. Promote the same app binary to staging. | Old binary, new handler, schema mismatch, replayed request. |
| G3.16 | Verified | Native REST | Exercise versioned resources and commands with a generated client. Verify method, status, Location, content negotiation, CORS and problem details. | HEAD, OPTIONS, omitted field, 405, 415, hidden row, invalid JSON. |
| G3.17 | Verified | HTTP validators | Reauthorize before 304. Race two conditional writes. One wins. Verify 428 for missing and 412 for stale preconditions. | Weak tag, changed role, shared cache, content coding. |
| G3.18 | Verified | Command retries | Race REST and GraphQL with one key. Commit one effect and receipt. Reauthorize on replay. Reject changed input. | Lost commit response, concurrent retry, expired receipt, revoked grant. |
| G3.19 | Verified | Global IDs | Refetch one object by opaque ID across both native APIs. Preserve stable identity through renames. | Composite key, wrong type, inaccessible tenant, old codec, keyless view. |
| G3.20 | Verified | Cursor pages | Walk a fixed dataset both ways via REST and GraphQL with equal results. Reject invalid scope and order. | Ties, nulls, deleted boundary, tampering, key rotation, empty page. |
| G3.21 | Verified | OpenAPI and tooling | Export scoped OpenAPI 3.1.1. Create and test a route via CLI and console. Same digest. Block breaking edits within a version. | Hidden property, duplicate operation ID, stale spec, old client. |
| G3.22 | Verified | Tenant isolation | Replay identical reads and writes for two tenants in three independent fixture projects. Compare final rows, errors, plans and lease counts. Zero cross-tenant effects. | Same key, nested insert, upsert, hidden join, wrong cursor, warm pool. |
| G3.23 | Verified | Migration scope | With two tenants, apply each DDL step to two databases, two schemas or one shared target. Rerun adds zero effects. Gate new tenants on catch-up. | Shared prerequisite, new tenant mid-rollout, duplicate runner, failed second target. |

Exit — Deploy one app artifact. Verify REST-only and combined builds. Publish standard revision and exclusions. Zero unexplained policy, response or write differences on its fixtures.

## G4 · Migration
Owner — Client APIs · Depends — G3 · Status — Planned

Prove transactional clients work after one-time conversion.

| ID | State | Feature | Acceptance | Edge cases |
|---|---|---|---|---|
| G4.04 | Verified | Relay migration · A9 | Migrate clients to global IDs and cursor pages. Verify refetch and paging without Relay routes. | Legacy URL, Node refetch, connection fragments, unknown client. |
| G4.05 | Verified | REST migration · A10 | Run converted clients on /api/v1 with the same grants and effects. Regenerate OpenAPI. Retire old paths. | Route collision, encoded path, missing argument, wrong verb. |
| G4.06 | Partial | Client certification | Verify Todo ownership, CRUD and paging plus UW Flow search, reviews and upgrades with migrated clients. | Hidden fields, conditional upsert, stale schema. Left: UW Flow's review screens; Todo is done. |
| G4.08 | Partial | One-time cutover | Rehearse migrated clients and service together. Fence the old writer. Restore without source dependencies. Prove no compatibility switches or legacy routes. | Late client, source drift, stale persisted hash, event in flight, write before rollback. |
| G4.09 | Verified | Scope check | Report excluded clients and sources by path. Block cutover until each dependency is retired or served independently. | Mixed query collection, hidden warehouse join, missing client, unsupported subscription (`_stream` alone since 23 December). |

Exit — Both pilots pass. Prove all excluded dependencies are accounted for. Verify one active writer.

## G5 · Extensions
Owner — Integrations · Depends — G3 · Status — Planned

Add remote logic and database events. No scheduler.

| ID | State | Feature | Acceptance | Edge cases |
|---|---|---|---|---|
| G5.01 | Verified | Actions · C4 | Typed sync and async Actions enforce permissions, HTTP transforms and result ownership. Verify OpenAPI import. | Malformed result, retry ambiguity, worker restart, wrong owner. |
| G5.02 | Verified | Remote schemas · C5 | Compose schemas and Apollo Federation entities under role restrictions. Validate outbound destinations. | Name collisions, changed schema, timeout, sensitive headers. |
| G5.03 | Verified | Remote joins · C5 | Batch duplicate keys. Restore order, nulls and paths. Explain partial mutation effects. | Fanout cap, missing key, downstream failure after local commit. |
| G5.04 | Verified | Database events · C6 | Capture external and API writes in the source transaction. Rollback emits nothing. | Bulk updates, trigger changes, deleted rows, worker outage. |
| G5.05 | Verified | Delivery and replay · C6 | Lease by token. Preserve event ID across retries. Test redelivery, manual invocation and retention. | Crash after send, stale ACK, exhausted retries, uncertain effects. |
| G5.06 | Verified | Tenant effects | Keep tenant and origin through event retries, remote joins and Actions. Reauthorize delivery after failover. | Deleted tenant, reused key, stale worker, changed endpoint. |

Exit — One app exercises remote joins and durable events. Prove duplicate-safe recovery and explicit partial failures.

## G6 · Operations
Owner — Platform · Depends — G4, G5 · Status — Planned

Close self-hosted Enterprise and management gaps.

| ID | State | Feature | Acceptance | Edge cases |
|---|---|---|---|---|
| G6.01 | Verified | Distributed limits · B3 | Both replicas enforce one budget and a declared limiter outage policy. | Clock skew, rolling upgrade, Redis partition. |
| G6.02 | Verified | Operational monitoring · B4 | Diagnose HTTP 200 failures, pool wait, event backlog and lag from dashboards and alerts. | Export outage, trace sampling, expired retention. |
| G6.03 | Verified | Caching · B5 | Separate templates, results and webhook caches. Prove revocation and expiry across replicas. | Shared query across roles, stale generation, cache loss. |
| G6.04 | Verified | Source routing · B5 | Verify read replicas, primary consistency, connection templates, dynamic secrets and pool budgets. | Replica lag, promotion, rotated CA, rolling restart. |
| G6.05 | Verified | Operator access · B6 | Validate SSO, directory bridge, scoped service users and durable administrative audit. | Provider outage, revoked permission, expired scraper identity. |
| G6.06 | Verified | Control APIs · C1–C3 | Cover metadata bulk modes, reload, inconsistencies, schema/query APIs, saved operations and native tooling equivalents. | Resource conflict, partial bulk, unsupported legacy calls. |
| G6.07 | Verified | Deployment · C7 | Signed packages, health, config, version, dump and explain controls pass upgrade, failover and restore drills. | Lost notification, incompatible downgrade, maintenance, active requests. |
| G6.08 | Partial | Agent efficiency | Run 30 tasks × 3 trials per arm. Target ≥90% success, no regression, ≥50% lower median tokens. | Failed retries, new schema, oversized output, permission changes. |
| G6.09 | Verified | REST across replicas | Replay a command on another replica. One durable effect. Revoke grants during rollout. Verify versioned docs, quotas, tracing and rollback. | Stale cache, replica lag, incompatible handler, late retry. |
| G6.10 | Verified | Migration recovery | Resume a partial rollout under load. Verify ledger and isolation on failover. Fence stale writers. Reconcile receipts and prove rollback. Bound pools across idle tenants. | Network partition, lost commit, failed migration, old primary, stale directory. |

Exit — Demonstrate multi-replica recovery and verify B1–B6 and C1–C7. Publish any unsupported Enterprise behavior.

## G7 · Connectors
Owner — Backend maintainers · Depends — G6 · Status — Planned

Certify transactional sources only. Keep analytics and OLAP independent.

| ID | State | Feature | Acceptance | Edge cases |
|---|---|---|---|---|
| G7.01 | Planned | Backend contract · C8 | Negotiate capabilities per source. Reject unsupported plans before execution. | Mixed dialect, incompatible transaction, missing feature. |
| G7.02 | Planned | PostgreSQL variants · C8 | Compare Citus, CockroachDB and supported distributions against their v2 fixtures. | Distributed joins, restricted extensions, retryable conflicts. |
| G7.03 | Planned | SQL Server · C8 | Verify tenant bindings, types, pagination, permissions and procedures independently. | Collation, numeric conversion, null sort, read-only source. |
| G7.04 | Planned | Connector adapters · C8 | Certify each remaining transactional connector against its matrix, tenant isolation and deployment tests. | Version skew, partial capabilities, unsupported writes. |
| G7.05 | Planned | Capability report | Every in-scope behavior has a passing fixture or verified tooling equivalent. Publish versioned deviations. | Undocumented dispatch, enterprise evidence missing, upstream change. |

Exit — Zero unresolved in-scope gaps. Publish migration evidence and functional coverage against v2.
