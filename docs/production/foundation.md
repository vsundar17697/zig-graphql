# Application-owned foundation

**The application owns main, composition, business logic, tests and deployment.** pg-gql supplies reusable engine packages and an optional ready-made server. Ordinary business logic runs in the application process. No extra service, webhook or engine fork required.

## Layers

| Layer | Responsibility | Detail |
|---|---|---|
| Application | Own main, business rules, tests and deployment. | foundation |
| API contracts | Bind REST and GraphQL to typed operations. | api |
| Tenant routing | Map a verified tenant claim to its database, schema or rows. | tenancy |
| Shared engine | Enforce grants, limits and transactions across callers. | G1.02 |
| PostgreSQL | Compile SQL, lease connections and enforce constraints. | G3.04 |

Choose database per tenant, schema per tenant or shared rows once per project. The CLI and console compile metadata, policies and routes into one revision. They operate across layers. The app chooses features. The engine enforces access.

## Ownership

| Path in a new app | Owner | Contract |
|---|---|---|
| build.zig, build.zig.zon, src/main.zig | App | Pin the engine package. Select features. Assemble one executable. |
| src/features/reservations/ | App | Domain types, handlers, rules, exported descriptors and tests. Editable after install. |
| project/, migrations/, fixtures/ | App | API names, role grants, SQL history, test seeds. |
| pg-gql packages | Engine | Compiler, planner, policy, transactions, transport, telemetry, tooling. |
| starter templates | Engine until copied | Copy once. Record origin and digest. Show upgrade diffs. Never overwrite app edits. |

Borrow shadcn’s ownership model for **feature source**. Keep shared execution and safety code versioned once. A package consumer can start from a template, an existing Zig app, or a clone. The stock server uses the same public interfaces with no application features registered. CI builds both. A downstream import of a private engine file fails the boundary test.

## Extension points

| Extension | App supplies | Engine guarantees |
|---|---|---|
| Domain module | Pure rules, named queries, commands and tests | Shared schema, validation, policy and transaction boundary |
| API bindings | Native REST routes, GraphQL fields or both | One registry, role-visible schema and scoped OpenAPI. No implicit exposure. |
| Tenant resolver | Verified claim mapping and placement directory | Pin one authorized tenant across every operation and effect. |
| App routes | Webhooks, static UI or custom protocols | Explicit route ownership. No shadowing reserved endpoints. Data access via scoped engine calls. |
| Services | Clients for payments, files or messaging | Dependency injection, bounded startup, reverse-order shutdown and test substitutes |
| Identity and telemetry | Verified identity provider and observation sinks | Authentication before policy. Observers receive redacted events and cannot alter results. |
| Data adapters | Typed source capabilities and codecs | Unsupported operations fail during planning. No silent fallback. |

App services start in dependency order. On partial startup failure, close initialized services in reverse order. On shutdown, stop admission, drain requests to deadline, then close adapters. No global singletons. Run two isolated app instances in one test process.

## Composition rules

1. Register modules explicitly at build/startup. No runtime code loading. Each declares ID, version, dependencies, optional API bindings, argument/result types, operation kind, policy requirements, effects and test fixtures.
2. Validate registrations against metadata and the catalog before publishing. Reject dependency cycles, duplicate IDs or API names, unknown grants, missing handlers and incompatible versions. Sort independent registrations for reproducible output.
3. The planner binds each permitted operation to a registered handler. Handlers receive typed input and a request-scoped context with verified principal, pinned tenant, authorized repository, deadline, cancellation, allocator, trace and effect writer. No HTTP request dependency.
4. Pure rules have no I/O. Queries use read-only access. Commands join the engine-owned transaction. Nested work uses the same lease. The engine owns commit, rollback and completion. Business failures have stable codes and explicit rollback semantics.
5. Custom writes declare the resources and effects they need. The same grants apply through REST, GraphQL, CLI, Zig and C. Hide generated writes that bypass domain transitions. Database constraints enforce invariants across concurrent writers. Review any privileged SQL separately.
6. External effects use durable intents. Dispatch after commit. Preserve idempotency keys. Remote Actions remain available for interoperability. No embedded scheduler.
7. Native Zig modules are trusted code with process authority. Interfaces guide correct use. Run untrusted extensions outside the process. Audit package dependencies and enforce import boundaries in CI.
8. Make registered operations discoverable through role SDL, scoped describe, explain and tests. Code changes require rebuild. Metadata-only changes can activate against a compatible binary. Bind handler contract and build identity to the release manifest.
9. Use the project standard for every module. No private compatibility switches or alternate policy paths. Enforce at compilation, activation and request execution.

## Proof feature · reserve the last seat

| Step | Expected result |
|---|---|
| Add reservations to a fresh consumer | Editable files appear only in the app. No engine patch. Re-adding shows a diff. |
| Declare reserveSeat and hide direct seat edits | Authorized role sees the command. Unprivileged role cannot invoke it through any adapter. |
| Test a pure rule | Reject invalid quantity with fixed inputs, no database or server. |
| Test with disposable PostgreSQL | Two requests race for one seat. One success, one domain conflict, one reservation and one durable event. |
| Fail a later mutation root | Reservation and event both roll back. No external call fires. |
| Run locally | One development command provisions the fixture, applies migrations and starts the app. Only the app and PostgreSQL are required. |
| Deploy | One app artifact includes the handler. The same binary passes the smoke test locally and in staging. No separate business-logic service. |
| Upgrade or roll back | Pin a new engine release, preserve app edits, rerun contract tests. Reject a bundle requiring an unavailable handler. Restore the prior compatible pair. |

**Boundary test.** If this feature requires editing core, duplicating policy, exposing raw SQL to callers or running a second HTTP service, G1 stays open for the violated boundary. G2 proves source installation and upgrades. G3 proves the concurrent command and deployment. G5 adds remote options.

**Trade-off.** One deployment simplifies development and transactions. A native bug can stop the host. Keep features small, bound memory and I/O, use failure injection and isolate workloads requiring independent trust or scaling.

[Workflow horizon](horizon.md) · [Mandatory standard](standards.md) · [Tenant routing](tenancy.md) · [API design](api.md) · [Phase checklist](phases.md) · [Runtime rules](architecture.md)

## Gaps against this contract

The layout and boundary hold. These parts of the contract are not met:

| Contract | Today | Gate |
|---|---|---|
| Fixtures live in the app | Seed data is in `dev/`; the example's database test is still in the engine's `test/app/` | Open |
| Deploy and roll back an app with its bundle | A contract pin refuses the wrong build, the archive carries `release.json`, and going back to an earlier build is rehearsed; the archive is not versioned with an app's bundle | G3 |
