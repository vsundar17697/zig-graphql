# Delivery roadmap and release gates

[Plan](README.md) · [Review](review.md) · [Principles](architecture.md) · [Acceptance matrix](parity.md)

Follow the [phase checklist](phases.md) and [app ownership rules](foundation.md). The first reuse proof is a downstream app with its own Zig command and tests. Use gates instead of calendar promises. Estimate after G1 using measured work on one read, one mutation, one metadata change and one failure case. Team size, pilot traffic, support obligations and time available for connector testing are unspecified. Target the transactional subset of v2. [Workflows](horizon.md) remain unscheduled. Streaming, analytics and OLAP are separate products.

## Sequence and exit evidence

| Gate | Owner and dependencies | Deliverable | Evidence required to exit |
|---|---|---|---|
| G0 · Establish truth | Maintainer and test owner | Reproducible package, release compiler, fixture manifests, v2 REST and GraphQL request corpus and migration report | A new checkout builds and runs without local-only files. Record matching, divergent and unverified cases. Check the two pilot reports against captured fixtures |
| G1 · Common engine | Runtime and policy, after G0 | Public packages, app-owned main, typed REST and GraphQL bindings, registered commands, tenant resolver, production configuration, limits, engine facade, plan-only executor, explicit ownership and transaction states. Basic telemetry | Close review P0s and ownership leaks. Run two users through one nested read, filtered write and denial on HTTP, Zig and C. No checkout for invalid plans. Demonstrate cleanup after every injected error |
| G2 · Project compiler | Metadata and developer tooling, needs G1 contract | Editable feature installation, local test workflow, native project representation, offline v2 importer, immutable isolation, migration targets, route compiler, logical name and placement maps, dependency graph, role schemas, versioned artifacts and CLI. First live generation swap | Import Todo metadata, run signed CRUD, prove a stable digest, conflict detection, drift detection, bounded reclamation and no implicit exposure. Replay stale metadata and failed activation |
| G3 · PostgreSQL production candidate | PostgreSQL, APIs and operations, needs G1–G2 | A1–A7, B1–B4 and C1–C3 for the first PostgreSQL release. Three separate isolation fixtures, native REST, OpenAPI, global IDs and cursor pages. One deployable app with local business logic | Pass all included fixtures, failure budgets, migration and rollback drill, load gate and on-call checklist. Report all remaining family gaps. Only certify transactional Todo operations |
| G4 · Client migration | Client APIs, after G3 | Convert REST and Relay clients. Verify persisted operations and identify dependencies outside scope. | Certify A1–A7, A9, A10 and applicable B/C rows with Todo CRUD and UW Flow search, reviews and upgrades. Verify cutover and revocation under load |
| G5 · Integrations | Extensions and delivery, after transaction, policy and metadata foundations | Actions, transforms, remote schemas and joins, federation, async work and DB events. | C4–C6 pass with failure and recovery tests. One app uses a remote join and a transactional DB event. No scheduler dependency |
| G6 · Operational and Enterprise equivalence | Platform engineering, builds on G3–G5 | Partial migration recovery, cross-replica command replay, distributed enforcement, routing, caches, HA, secrets, SSO, admin APIs, observability and tooling completeness | Close B1–B6 and C1–C7 against the supported scope. Every reference item mapped to a test, equivalent, approved deviation or documented blocker. Test two active replicas during cutover and restore |
| G7 · Transactional connectors | Backend owners, after PostgreSQL certification | Complete in-scope C8 adapter families, connector capability reports, capability and migration report | No unclassified items and no blocked, partial or unverified in-scope behavior. Publish editions, versions, exclusions and upgrade instructions. Prove a standalone build from each converted project |

G0–G2 are highest priority. Handle production auth, observability and reliability from the first slice. G6 closes the broader deployment matrix. A pilot requiring a later feature waits for its evidence or pulls that dependency forward. Never infer a supported feature from the milestone number.

**Horizon.** CRUD and app commands underpin future versioned workflows. Require built-in tests for legal and rejected transitions, guard outcomes, persisted effects and restart. Track proposals separately from release gates.

## First engineering backlog

Each change is independently reviewable. Keep behavior-preserving changes separate from changes to public behavior.

| Order | Change | Done when |
|---|---|---|
| 01 | Capture the current working tree as a reproducible baseline, reconcile CI, docs and toolchain | A clean package and working checkout pass the same suites. No ignored source is required |
| 01b | Define the public app contract and feature template | A new app can own main, inject services and register a local command without private imports. |
| 02 | Promote the [diagnostic comparison](compare.py) into fixture-driven replay | Capture expected v2 responses, status, ordered output, role SDL and drift. Add missing update-many and wrong error shape as explicit known differences |
| 03 | Define public, management, embedded and explicit local-dev configurations | Missing production identity fails startup. Protected telemetry needs no admin secret. Listener tests cover default, local, anonymous, signed and admin contexts |
| 04 | Repair ownership, diagnostics and transaction finalization before moving code | Allocation-failure tests pass. Failed rollback discards the lease. Confirmed commit plus output failure and unknown commit have distinct observability. Marker values stay out of logs |
| 05 | Extract verified session, pinned tenant, project generation and prepared read contract | HTTP, builder and C call one prepare path. Denied sibling fields and invalid variables take zero leases. Introspection uses the same role schema |
| 06 | Port the mutation path to the same contract | Validate every root before execution. Exercise returning, triggers, upsert branches, empty filters, pre- and post-image checks, transaction grouping and zero-row semantics |
| 07 | Add request budgets, checkout deadline and resource simulator | Bounded work through parse, execute and completion. The seeded simulator reproduces a late cancellation, lost commit response and failed cleanup, then proves recovery |
| 08 | Compile Todo metadata and issue a stable, explainable bundle | Two builds agree across architectures. All source paths accounted for. Invalid permission metadata blocks publishing and produces a precise path |
| 09 | Add describe, plan, test, apply, export and rollback to a shared command service | CLI and console produce the same plan and stale-base diagnostics. Only changed resources are necessary for ordinary edits |
| 10 | Build a two-role migration proof and benchmark | Repeat clean install and populated migration. Compare original and converted operations and database snapshots on both engines. Report total tokens, CPU, peak memory and DB work |

Do not freeze a stable C ABI, extract every proposed module, rewrite the HTTP server, replace libpq or add a generic plugin host before these tests expose the required boundaries. Frontend contracts, the reference suite and operational dashboards can evolve alongside the core.

## Proof projects and test strategy

- **Todo** — use the [pinned application](../archive/hasura-todo-pilot.md). Recreate the original schema, hidden credentials field, signed users, owner preset, list, insert, toggle, clear, cursor paging and an additive migration. Reject mismatched owner, wrong role and expired identity. Convert source wildcards to explicit grants. Verify new columns stay hidden.
- **UW Flow** — use the [pinned project](../archive/hasura-uwflow-pilot.md). Retain original migrations and use synthetic data. Include enums, arrays, full-text objects, cross-schema references, custom aliases, tracked search functions, nested fragments, conditional review upsert and a populated down/up migration. A reduced three-table query is insufficient.
- **[Tenant isolation](tenancy.md)** — run identical operations against two tenants with overlapping keys. Test one canonical schema in three independent projects. Reject retired roots. Alternate requests on warm pools and rehearse target failure under load. Any foreign result, write or event blocks release.
- **Independent domain test** — implement a synthetic multi-tenant resource reservation using a named transaction and DB constraint. Simultaneous last-slot requests yield exactly one reservation. Confirm read isolation, denied direct state edits, one durable intent and duplicate-safe handling. Use this to expose limits of generated CRUD before promoting first-class workflows.
- **Test pyramid** — pure module tests and allocator failure injection on each change. Property tests compare policy algebra, normalization and SQL rendering with simple independent oracles. Fuzz lexer, parser, coercion, metadata and wire decoders. Run seeded transition simulations and save minimized failures. Run pinned real PostgreSQL, TLS, least-privilege, reference HTTP, external C and browser tests in CI. Run longer soaks, backend matrices and upgrade/failover drills before releases.

For differential testing, give each engine a fresh copy of the same seed, deterministic IDs and equivalent identity providers. Compare the original and converted requests through the migration map. Assert the standard wire format independently. Normalize only agreed nondeterminism such as timestamps or request IDs. Compare HTTP headers, role-specific introspection, errors and codes, nullability, order, event records, database deltas and sequence effects. Where SQL order is unspecified, test with a unique explicit order or compare multisets. Verify negative outcomes independently, even when both engines agree. Re-run failures under a recorded seed and capture compiler, build, database and fixture identifiers.

## Proposed operating targets

These are initial hypotheses for the first release. Actual results remain unmeasured. Calibrate at G0 on a dedicated host. Preserve raw distributions and publish failed runs.

| Question | Measurement and decision |
|---|---|
| Is migration complete? | 100% of required fixture assertions pass. Zero silent metadata drops, unexplained role-schema changes, forbidden data or effect mismatches. Publish denominators by feature family and include skipped and blocked cases |
| Is the engine efficient? | Same machine class, pinned DB and indexes, connection cap, auth, payload and cache state for Zig, v2 and direct SQL. Measure repeated warm and cold runs at 1, 16 and 64 clients. Initial target at matched throughput is p95 within 10% of v2 and at least 25% lower CPU per successful request or peak RSS. Record p50, p99, errors, queueing, allocations, bytes, SQL count and DB CPU. Reject apparent wins from weaker semantics or shifted DB load |
| Is the comparison representative? | Start with 100k parent and 1M child rows across 100 synthetic tenants, skewed fanout and one hot tenant. Mix 40% point reads, 25% nested lists, 15% bounded counts, 15% scoped writes and 5% validation failures. Add separate large JSON, cold catalog and tenant churn tests. Report each class separately |
| Does overload recover? | 30-minute steady state and 24-hour release soak. Double measured sustainable arrival rate for 60 seconds. Keep process and DB resources within configured caps. Return to baseline latency and error bands within 60 seconds after load normalizes. No lease loss or continuing heap growth after warm-up |
| Do effects recover? | Crash a worker after commit and before acknowledgement. Verify stable intent IDs, bounded retry, no duplicate business effect and correct tenant ownership on recovery |
| Can agents do useful work cheaply? | Freeze 30 tasks across the proof projects with the same model, tokenizer, prompts, tools, seed policy and completion tests. Compare native scoped commands with the same engine using full schemas and file edits. Run each arm three times. Target at least 90% task completion, no decrease versus control, at least 50% lower median total tokens per successful task and no elevated access. Report p90, failed attempts, context, tool responses, repair loops and time |
| Does the abstraction cover the intended work? | Before running tasks, classify required backend behavior and freeze acceptance tests. Target at least two thirds of tasks completed using declarative metadata, policies and saved operations alone. Count custom SQL, external services and engine modifications separately. If this fails, identify missing primitives or narrow the claim |

### Operating contract

Emit request and trace IDs, deployment revision, operation kind, sanitized error class, DB duration, pool wait, rows, bytes, cache state, authorization outcome and event backlog age. Keep operation hashes and request identifiers in sampled traces or controlled logs. Use bounded dimensions for metrics. Distinguish expected client failures, execution errors in successful HTTP responses and service failures. Export OpenTelemetry asynchronously through bounded buffers. Make audit writes durable for administrative changes. Dropped diagnostic samples must be visible.

For planning, assume a 99.9% monthly service success goal for eligible requests. Report all rejected and timed-out work separately, including overload. Alert on sustained error-budget burn, high pool wait, aged event leases, stale revisions, abnormal cache misses and DB failover. Exercise each alert with an incident runbook and named owner. Propose a 30-minute recovery objective and five-minute data loss budget for the pilot. Confirm these with storage operators through restore drills before committing. External database operators own backup execution unless the deployment explicitly assigns it elsewhere.

### Production release and rollback

1. **Build** signed, versioned server, CLI, C header/library and console artifacts from a clean tree. Record Zig, libpq, TLS, OS, architecture, SBOM, checksums, supported DB majors, standard revision and known differences. Test non-root containers and an external consumer.
2. **Prepare** a DB backup and restore test, pinned old binary and bundle, forward-compatible schema migration and rollback procedure. Verify connection capacity across peak replicas including rolling replacements, management, workers and safety reserve. Separate migration credentials from runtime roles.
3. **Stage** by importing a real project into an isolated environment. Test configuration drift, policy revocation, long transactions, remote failure, two replicas and graceful shutdown. Rehearse old and new versions concurrently against compatible schema. Run the trace, log redaction and incident drills.
4. **Canary** only side-effect-free reads with authorized data handling. Never mirror writes. Route each write to a single engine. Fence event workers before transferring ownership and reconcile pending IDs. Ramp by project or stable cohort. Hold if errors, latency, resource or queue thresholds breach.
5. **Stop immediately** on cross-role data, silent contract loss or unexplained writes. Isolate affected routes. Keep ambiguous outcomes for reconciliation. Restore the last compatible artifact and routing only when its policy remains safe. A known policy failure requires a forward fix or denial. Verify data, event ownership and revision convergence before resuming.
6. **Contract** old columns and features only after rollback windows close and older generations and clients are retired. Record final evidence and remaining differences in the release manifest.

## Design review checkpoints

| Risk that could invalidate the plan | Early test | Decision if it fails |
|---|---|---|
| Metadata translation smooths over semantic differences | Distinct insert/update checks, write-only roles, inherited permissions and legacy naming | Add an explicit migration step or block the import |
| Reuse turns into several public execution paths | Run identical denials through every entry point | Reduce the public surface. Make raw access a separate package and keep ABI experimental |
| Large schemas make role expansion unaffordable | Compile 10, 100 and 1,000 roles, swap revisions repeatedly and measure peak memory | Share immutable structures or lazily materialize role projections with bounded caching |
| Shared plans leak private values or inflate memory | Alternate identities and revisions continuously in a hot cache | Disable the cache until isolation is proven. Keep template values late-bound |
| Blocking calls or SQL-side JSON dominate latency | Profile pool hold time, copies, DB CPU and worst-case cells | Evaluate async libpq, bounded row/chunk decoding or alternate shaping only against the measured bottleneck |
| Legacy behavior spreads into runtime | Count per-family defects, unowned controls and migration exceptions each release | Remove compatibility switches. Improve the offline importer |
| Agent savings come from skipping work | Blind acceptance tests across unfamiliar projects and a held-out schema | Fix discovery or diagnostics. Reject the savings claim when correctness or authority differs |

A gate closes with a reproducible artifact, tests, owner and rollback procedure. Feature count, lines of code and one successful demo are insufficient evidence.
