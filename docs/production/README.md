# pg-gql · Production engineering specification

13 December 2026 · Proposed delivery plan · Reference [Hasura GraphQL Engine v2.50.3](https://github.com/hasura/graphql-engine/releases/tag/v2.50.3)

**CRUD and workflows cover much of what applications need.** Build transactional CRUD first with REST and GraphQL over PostgreSQL. Add first-class workflows and functional coverage on the [horizon](horizon.md). A developer should be able to migrate a project, see every behavior change, and run it self-hosted. An agent should be able to discover or change one capability without reading a repository or regenerating an application backend. The runtime must work with zero model calls.

**Recommendation.** Keep the working compiler, libpq, tests and console. Move decisions about identity, schema, policy, limits and transactions out of individual transports. Prove the resulting architecture by serving one real application over HTTP and through a library with the same behavior. Expand feature families against a pinned v2 corpus. A wholesale rewrite would discard the best evidence in the repository.

| Read next | What it decides |
|---|---|
| [Agent mission](../../MISSION.md) · [Execution handoff](handoff.md) | Execution loop, context resets and next action |
| [Project dashboard](../../view.html) · [Phase checklist](phases.md) | Current work, acceptance tests, edge cases and learnings |
| [The way to 1.0](../roadmap.md) | **What comes next.** Where the pages below disagree with it, it holds |
| [Workflow horizon](horizon.md) | Future state machines, functional testing and coverage. Separate from G0–G7 |
| [Project standard](standards.md) | Required inputs, fixed conventions and one-time migration |
| [Tenant routing](tenancy.md) | Stable client names, verified claims, fixed isolation and migration targets |
| [API contracts](api.md) | REST and GraphQL, shared IDs and cursors, client migration |
| [Application foundation](foundation.md) | App-owned source, in-process business logic, testing and deployment |
| [Assessment](assessment.md) | What works today, against Hasura v2, the trade-offs and what is next. 29 December |
| [First review](review.md) | The same on 13 December, with blockers since fixed |
| [Architecture and Zig rules](architecture.md) | Module boundaries, contracts, TigerBeetle practices, memory and concurrency |
| [v2 coverage and acceptance](parity.md) | API families, allowed differences, migration and capability tests |
| [Delivery and production gates](delivery.md) | Implementation order, next changes, measurement, cutover and rollback |
| [Reference inventory](reference.tsv) · [generator](inventory.py) · [live comparison](compare.py) | Auditable inputs to a migration test suite |

## Product decisions

| Binding decision from the project owner | Engineering consequence |
|---|---|
| Application owns the executable | Install editable Zig feature source over pinned engine packages. Add local business logic without another service |
| CRUD and workflows | Build the transactional foundation first. First-class workflows and built-in state machine coverage belong on the horizon |
| Independent systems | Exclude data streaming, analytics, OLAP and warehouse queries from every phase and from the workflow horizon |
| One mandatory project standard | Use Hasura v2 as the capability baseline. Translate projects and clients once. No alternate runtime dialect, DDN dependency or compatibility flags |
| Isolation is immutable per project | Pick database, schema or shared rows at setup. Derive migration scope from the locked choice. No in-place switch |
| Tenant routing belongs in core | Resolve verified tenant identity to an authorized storage binding. Derive stable names independently of placement |
| First-class REST and GraphQL | Publish typed operations independently. Share IDs and keyset pages. Migrate existing clients to one contract |
| Self-hosted first, modular libraries and native tooling | One engine package used by a server, CLI, console backend and embedded clients. Deploy as one process by default. Permit separate worker processes when isolation warrants it |
| Convert external metadata once | Read v2 project files and JSON exports, preserve intent, report incompatible paths, and compile to a versioned native contract. No requirement to run the stock CLI or Console |
| First-class PostgreSQL, then other transactional sources and self-hostable Enterprise equivalents | Implement PostgreSQL directly in process. Keep other adapters optional. Deliver security and telemetry foundations early |
| Exclude scheduled features | No cron, one-off scheduled triggers, or general scheduler. Reject scheduled metadata with a migration report. Retain database-change events and asynchronous Actions. Delivery retries and internal maintenance serve those features only |
| Agents can address every capability | Every console operation must have a typed, automatable equivalent. Deployment owners decide authority through ordinary roles and credentials. No special agent privilege, mandatory approval policy or model dependency |
| Modern Zig, mature dependencies | Pin Zig 0.17.1. Keep libpq private to its adapter. Favor reliable implementations of cryptography, transport and file formats over rebuilding them |

The following are proposed engineering choices. Treat the first production milestone as a **certified PostgreSQL subset**. Track functional coverage across the complete supported matrix, including later source families and Enterprise equivalents. Hosted infrastructure, billing, account provisioning, operational SLAs, and a user directory are outside the engine. A compatible authentication integration consumes externally issued identity. Developer-facing SSO is a separate operator concern.

## Three proofs of value

1. **Migration.** Convert Todo and UW Flow once. Regenerate affected clients and verify grants, results, search, reviews and DB effects against source fixtures. Rebuild without source metadata. Block unresolved dependencies.
2. **Reuse.** An application embeds the engine and gives it the same compiled artifact, session, operation and variables as the server. After transport normalization the result, policy decision, DB effects and error class match. A denied action produces no database checkout. A Zig or C host can opt into lower-level driver APIs through an explicitly separate package.
3. **Deterministic application development.** A developer or agent adds a resource, relationship, policy and saved operation. A small structured change yields a reproducible role-schema diff, impact list, test result and build digest. Repeating the work from identical inputs yields identical semantic artifacts. Production data, transaction outcomes, wall clocks and remote services remain external inputs.

## Critical judgments

**Where this abstraction wins.** Relational CRUD, relationships, derived reads, user-specific permissions, explicit state transitions and mechanical API evolution are strong candidates. Measure the claim that this covers most application work using complete tasks across several apps. Do not equate the fraction of generated fields with useful coverage.

**Where the abstraction ends.** A booking service must arbitrate the last seat in one transaction. Expose a named command backed by a constraint and transactional function, reserve transitions for that command, and deny ordinary updates to its protected fields. A payment provider can remain uncertain after a timeout. Surface that outcome and an idempotency key to application logic. A GraphQL mutation spanning a remote service cannot promise global rollback.

**Trade-off.** One standard reduces runtime paths and test combinations. Coordinating client releases costs more during migration. Measure manual edits, blocked imports and cutover time on both pilots. Improve the converter for recurring problems. Keep legacy parsing outside the server.

**Complexity discipline.** Modularity means independent tests, explicit contracts and one owner of each invariant. It does not imply a process per module, a universal plugin ABI or one planner per transport. Keep the existing package structure until a concrete dependency or test justifies a split. Every new feature must describe its schema, authorization, limits, observability, upgrade path and tests.

## Remaining decisions with proposed defaults

- **Product and pilot owners.** Inventory client versions, automation and release windows. Require every active consumer to pass migration tests before cutover.
- **Engineering, before first deployment.** Start with PostgreSQL 16 as the reference and test additional supported majors before advertising them. Assume Linux x86-64 and arm64 deployment and macOS arm64 development. Publish a supported matrix based on passing artifacts.
- **Operations, before setting service objectives.** Select hardware, traffic mix, maximum query size, pool budget and outage objectives from the pilot. The thresholds in [delivery](delivery.md) are experiment proposals.
- **Maintainers, before parity sign-off.** Confirm versioned Enterprise behavior through authorized test deployments or fixtures. Record unverified features as such. Review release and third-party licensing before distribution. Use upstream behavior and design lessons without depending on private implementation code.

This specification takes precedence for planning over the earlier milestone lists. Runtime behavior remains as documented in the [assessment](assessment.md) until the corresponding gates pass.
