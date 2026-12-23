# Architecture · A deterministic core with replaceable adapters

[Plan](README.md) · [Contracts to match](parity.md) · [Release gates](delivery.md)

## The application owns composition

[Foundation contract](foundation.md) · The app selects engine packages and registers its own Zig features. A ready-made server is one composition. Native commands lower to authorized execution steps inside the app, alongside generated PostgreSQL operations. Remote calls are optional. No app-specific logic belongs in core.

## CRUD now, workflows later

App commands own business decisions. Keep the core responsible for policy, transaction boundaries, durable intents and replay. The [workflow horizon](horizon.md) builds reusable, versioned state machines and test coverage on these primitives. Current delivery requires no workflow runtime.

Requests return bounded results. Cursor pages and scoped counts support transactional screens. Diagnostics describe engine health. A subscription is a query read again, under the same policy ([0034](../decisions/0034-subscriptions-are-queries-read-again.md)). Streaming, data pipelines, analytics and OLAP queries belong to independent systems. No warehouse adapters or dependency on those systems.

## One standard at every entry point

[Project standard](standards.md) · A separate, offline importer converts source metadata and client dependencies. Only the resulting project passes to the ordinary compiler. Keep the importer out of the server dependency graph. Fresh and converted projects with the same declarations produce identical semantic artifacts. Reject unknown settings and bypass flags. CLI and console use the same validator as embedded hosts.

## API boundary

The [API contract](api.md) separates transport from operations. The project compiler resolves each binding to an operation, allowed input sources, projection, errors and policy dependencies. Publish route tables, role SDL and OpenAPI from the same immutable revision. Route lookup pins that revision through response encoding. An adapter must never invent a grant.

REST and GraphQL share handlers, identity and keyset paging. Keep HTTP validators, status codes and GraphQL completion in the adapters. Convert legacy codecs, names and Relay clients offline.

## Tenant boundary

[Routing contract](tenancy.md) · Lock one isolation model per project before any tenant registration or migration. Derive migration targets from this record. Separate public names, logical resource IDs and physical locations. Resolve a verified session to an authorized tenant before schema access. Pin one compatible directory snapshot with the project generation. Every read, command and embedded call inherits the same context. A project with one tenant uses the same model and resolver.

## The unit of reuse

An engine instance owns an immutable description of one project revision, a placement directory, a bounded set of source handles and explicit resource limits. Multiple instances may coexist in one process. A request supplies a verified session, operation and variables. The engine returns a bounded typed result plus a classified outcome. Both the server and embedded hosts use this same interface. No database, process environment, HTTP header or LLM lookup is necessary to compile a captured catalog and project.

~~~text
normalized project / typed patch               Postgres introspection
                 |                                      |
                 v                                      v
        normalized project  +  captured catalog  +  standard revision
                                  |
                       resolve, validate, compile
                                  |
            revision bundle / role schemas / policies / dependency graph
                                  |
         management service --- publish ---> immutable generation
                                                     |
GraphQL, REST, Zig, C -> verified session + tenant membership
                                  |
                 pinned generation + tenant binding set
                                  |
              parse -> validate -> bind -> authorize -> estimate
                                  |
                 typed logical plan with response shape
                                  |
             bind placement -> physical steps + resource limits
                     |                    |                    |
               PostgreSQL + local   remote adapters      event delivery
               Zig handlers
                     |                    |                    |
               typed outputs ------> completion          durable records
                                          |
                             API envelope or host result
~~~

Event capture belongs to the source transaction. Delivery runs independently after commit. A telemetry interface observes each transition. It cannot change a policy decision.

## What to borrow from Hasura v2

| Upstream evidence | Design decision for pg-gql |
|---|---|
| [Schema cache and invalidation](https://github.com/hasura/graphql-engine/blob/v2.50.3/server/src-lib/Hasura/RQL/DDL/Schema/Cache.hs) | Compile dependencies and role schemas at publication. Start with a full rebuild. Only introduce incremental invalidation after measuring rebuild cost, and compare incremental results against full builds |
| [Execution planning](https://github.com/hasura/graphql-engine/blob/v2.50.3/server/src-lib/Hasura/GraphQL/Execute.hs) and [backend steps](https://github.com/hasura/graphql-engine/blob/v2.50.3/server/src-lib/Hasura/GraphQL/Execute/Backend.hs) | Separate GraphQL semantics, policy-bound plans, source-specific execution and completion. Group work at the source boundary. Keep PostgreSQL features expressible without encoding them as a remote protocol |
| [Same-source mutation grouping](https://github.com/hasura/graphql-engine/blob/v2.50.3/server/src-lib/Hasura/GraphQL/Transport/HTTP.hs#L471-L507) | Determine transaction scope at planning time. Return it in explain and automation output. Group eligible PostgreSQL roots and describe partial effects for mixed execution |
| [Metadata storage](https://github.com/hasura/graphql-engine/blob/v2.50.3/server/src-lib/Hasura/Metadata/Class.hs) and [event handling](https://github.com/hasura/graphql-engine/blob/v2.50.3/server/src-lib/Hasura/Eventing/EventTrigger.hs) | Separate project history from application storage. Share delivery, retry and metrics primitives between DB events and asynchronous Actions while preserving their different capture semantics |
| [v2.50.3 release lessons](https://github.com/hasura/graphql-engine/releases/tag/v2.50.3) | Verify reclamation across repeated schema swaps and bound response output. Include slow consumers and old-generation retention in every release soak |

## Ownership and dependency rules

These are logical package boundaries. The first refactor can introduce only a project compiler and an engine facade. Each boundary should have a test that imports it without starting the server.

| Boundary | Owns | Must never own |
|---|---|---|
| Offline importer | Source JSON/YAML, conversion diagnostics and client edits | Runtime dependencies or direct publication |
| Project formats | Standard project files, migrations, source locations, diagnostics | DB connections or runtime policy decisions |
| Catalog and compiler | Typed entities, stable names, role projections, operator registry, dependency IDs and bundle | Listening sockets, user tokens, secret values |
| Identity | Credential verification, claim mapping, role choice and session lifetime | Table grants or SQL |
| Tenant routing | Membership, logical source mapping, binding epoch, target readiness and fencing | Public API names, arbitrary connection strings from callers or per-field routing |
| GraphQL | Lexer, document model, static validation, operation selection, coercion, field merging, introspection and typed completion | libpq, bearer headers or metrics transport |
| Policy planner | Typed operation IR, permissions on every use of a field, presets, checks, estimated cost, transaction groups | Connector wire JSON, unverified join definitions |
| PostgreSQL | Introspection, feature mapping, SQL AST, rendering, parameter codecs, row decoding, pooling and cancellation | HTTP, global configuration or a second implementation of policy |
| Execution | Resource reservations, scheduling, pinning, completion order, cleanup, error categories and cancellation | Reinterpreting permissions after planning |
| Effect delivery | Durable intents and retry state | Recompiling grants or direct unrestricted data access |
| Control service | Describe, validate, plan, apply, export, migration ledger, optimistic concurrency, audit | UI state, independent schema inference or plan construction |
| Adapters | GraphQL HTTP, REST, C ownership, CLI formatting, console UI, tracing exporters | Separate business logic or rules for agents |

**Current module migration.** Keep `graphql_parser` syntax and `graphql_schema` type construction. Extract protocol-independent binding from `to_ir`. Move role compilation from `http_server/roles.zig` beside project compilation. Move `select_policy` and `write_policy` from executor helpers into the shared planner. Keep the useful parts of `ndc_ir` as internal typed expressions. Isolate request-defined relationships and wire decoders as trusted development tools. Preserve `sql_gen` as the PostgreSQL renderer, `pg_wire` as its libpq implementation, and `query_builder` as a second operation producer. Put `executor` behind the public facade. The console consumes the same resource descriptors as the CLI.

**Dependency direction.** Composition roots construct services. Inner code consumes typed values and narrowly scoped interfaces. Pure tests import no network or C code. Compile-time parameterization is appropriate for a bounded set of backends or a simulation clock. Use runtime function tables only where hosts must swap implementations without recompiling. Start with direct calls. Measure code-size and compile-time costs before multiplying generic specializations. A compile-time package boundary prevents accidental bypass by maintainers. It cannot sandbox a host that owns the process or database credentials.

## Contracts and state transitions

| Proposed operation | Inputs → outputs | Invariant |
|---|---|---|
| discover | source handle + scope → catalog | Captures facts. Discovery alone never publishes a resource |
| compile | project + catalog + standard revision + compiler version → bundle or sorted diagnostics | Same semantic inputs yield the same digest in a fresh process |
| resolve | verified session + project + directory → pinned tenant context | Only active, authorized placements. No fallback on lookup failure |
| describe | bundle + tenant context + principal + path + page → capabilities | Returns only visible fields and operations, with stable IDs and revision |
| prepare | pinned generation + tenant context + session + operation + bindings + limits → opaque request plan | Binds all roots before checkout. Unresolved or unauthorized input cannot be executed |
| execute | request plan + deadline + cancellation → result and effect status | Uses the pinned generation and tenant binding through completion and releases resources on every path |
| propose / activate | candidate + expected revision → impact report or publication receipt | A stale revision conflicts without partial activation. A failed candidate does not replace the active generation |

Expose a Zig engine API with allocator, clock, cancellation and observer explicit at construction or request entry. The C API should use size/version-tagged configuration, opaque handles, pointer-length inputs, owned results, stable error codes, paired frees, a thread-use contract and explicit cancellation. Document who owns all bytes and whether inputs survive the call. Introduce a versioned facade beside the existing experimental symbols. Release it only after external C consumers compile, link and exercise success and failure paths.

### Publication and project lifecycle

1. Verify project identity and immutable isolation model. Import a project to a canonical typed representation with source paths. Resolve secret references by name. Capture schema, columns, type qualifiers, keys, constraints, functions and dependencies in a consistent view. Preserve direction, cardinality, collation and nullability. Distinguish explicit exposure from wildcard tracking.
2. Validate names and collisions, relationships, scalar codecs, operations, permissions, remote snapshots and unsupported capabilities. A manually declared object relationship needs evidence of uniqueness. Reject unsupported rules. Never replace a failed predicate with true.
3. Produce a portable manifest with format version, isolation model, standard revision, normalized metadata digest, catalog dependency fingerprint, compiler build, role SDL hashes, policy hashes and operation hashes. Sort maps deterministically. Preserve semantically ordered lists, mutation order, aliases and response field order. Exclude timestamps, process addresses, random hash seeds, local OIDs and secrets from semantic identity. Resolve database-local IDs at activation.
4. Separate SQL migration history, metadata revision and active compiled generation. Maintain append-only revision records and an active pointer in a dedicated control schema or database. File mode loads the same immutable artifact on restart. Never edit Hasura's private catalog in place.
5. Compare-and-swap the active pointer, then swap the in-process immutable handle. Readers pin under a short lock and decrement on completion. Reclaim old arenas once pins reach zero. Use notifications as hints and reconcile against durable revision sequence numbers. Ignore stale events. Expose desired and observed revision per replica. Bound simultaneously resident generations and reject reload under memory pressure.
6. For restrictive policy changes, fence old replicas and cancel or reauthorize pending requests before acknowledging cutover. A normal rolling deployment permits mixed versions only for compatible changes. Validate tracked DB drift before readiness and periodically thereafter. On drift, isolate affected operations or fail readiness. A rollback reactivates a still-compatible artifact. It cannot undo external side effects or destructive DDL.

### Authorization and query execution

Treat an administrator as an explicit principal. Every application path must produce a verified session or a configured unauthenticated role. Security-sensitive inputs come from a trusted provider. Apply policy first to the visible API and independently to each data access. A hidden column may be needed inside a policy. Its existence confers no permission to select, filter, group, sort, aggregate or return it.

For a user reading their tasks and each project's owner, bind the verified user ID as a parameter on the task scan. Intersect the caller's filter with that condition. Apply project and owner grants to their own joins, including relationship predicates, order and aggregate paths. If the joined object is invisible, preserve the allowed parent where the schema permits null. A user-supplied ownership condition cannot enlarge results. Test this against a small independent in-memory evaluator and actual PostgreSQL.

For each mutation, independently determine writable columns, presets, pre-image filter, insert or update check, and visible returning selection. Validate the entire operation first. Execute roots in order. For a PostgreSQL group, begin once, apply transaction-local settings, perform authorized operations, check resulting rows including trigger changes, and commit only after all checks pass. Keep domain-specific zero-row conflict semantics in named commands. Validate v2 CRUD affected-row behavior against the reference.

Use separate classifications for request rejection, execution failure before commit, confirmed rollback, durable commit, commit outcome unknown and response delivery failure. A disconnection after a commit request cannot prove rollback. Never transparently retry this state. Expose a correlation ID and operation-specific reconciliation mechanism. Reuse a connection only when the transport is healthy, [libpq transaction status](https://www.postgresql.org/docs/16/libpq-status.html) is idle, session state has been reset and no late cancellation can reach a new borrower.

### PostgreSQL specialization and future connectors

Keep the existing SQL AST and parameter binding. A type descriptor owns catalog matching, input coercion, output representation, permitted operators, aggregate result types, array handling and precise diagnostics. Include schema-qualified types and type modifiers. Identifiers come from the resolved catalog and are quoted. All runtime values bind through typed slots. Verify numeric precision through database, JSON, C and browser boundaries. Define one lossless encoding per scalar and regenerate clients during conversion.

Use a capability description per source for reads, writes, joins, operators, transactions, event capture and explain. A physical step contains a typed backend payload, expected shape and limits. PostgreSQL lowers local nested reads to SQL-side JSON. Measure one statement per data root initially. Require bounded query count independent of the number of parents. For remote joins, gather keys, deduplicate, batch with hard fanout limits and reconstruct in original order, preserving nulls, duplicates and paths. Fail compilation for unsupported semantics. Introduce a second backend only when its own conformance fixture exists.

Partition physical plans and pools by the [tenant isolation rules](tenancy.md). Keep two caches separate. A template cache keys on generation, role and policy shape, dialect, operation and input shape, including directives affecting SQL. Bind all values afresh. A result cache additionally requires every visibility-affecting value, source routing, variables, revision and freshness policy. Disable it for volatile or unclassifiable dependencies. Scope cache storage to the project, cap bytes, expire entries and prove revocation behavior. A cache miss must always be correct.

### Remote calls and durable effects

**Outbound execution.** Resolve declared destinations and secret references at configuration time. Limit destinations, forwarded headers, redirects, request and response bytes, concurrency and timeouts. Separate remote schema refresh from live traffic. Validate remote outputs against the pinned contract and attach errors to their original field paths. Suppress retries on non-idempotent remote writes. A command declares the effects it can have and which outcomes can be reconciled.

**Events.** Capture database changes in a transactional trigger on the source so commits from other clients also generate intents. Store an event ID, trigger version, minimal payload or reference, attempt count, status, next eligibility time, lease token and expiry. Commit a lease before dispatching, then acknowledge by token so stale workers cannot mark another attempt complete. Use bounded retries with jitter and a terminal failed state with manual redelivery. At-least-once delivery permits duplicates. Pass the stable event ID to receivers for deduplication. Quarantine uncertain non-idempotent effects for reconciliation. Keep payload retention separate from audit metadata. Async Actions can reuse dispatch and leases, with distinct result ownership and retrieval permissions. None of this requires user-defined scheduled jobs.

## TigerBeetle principles adapted to this engine

Use [TigerStyle](https://github.com/tigerbeetle/tigerbeetle/blob/700761beba6448ca0685f5ab112a6edc95696a83/docs/TIGER_STYLE.md), the [VOPR simulator](https://github.com/tigerbeetle/tigerbeetle/blob/700761beba6448ca0685f5ab112a6edc95696a83/src/vopr.zig), [state machine](https://github.com/tigerbeetle/tigerbeetle/blob/700761beba6448ca0685f5ab112a6edc95696a83/src/state_machine.zig) and [liveness testing](https://tigerbeetle.com/blog/2023-07-06-simulation-testing-for-liveness/) as engineering references. The rules below are proposals for pg-gql.

| Principle | Apply here | Review or test evidence |
|---|---|---|
| Prioritize safety, then performance and developer convenience | Keep safety checks in production by default. Separate invalid input, resource exhaustion and external failure from programmer errors. Assert internal invariants at construction and consumption | A rejected operation is a typed error. Every executable field has a resolved ID and a permission decision. No reachable assertion depends on unvalidated input |
| Make work finite | Use bounded stacks or explicit depth checks before descending into syntax, variable values, filters and plans. Separate expansion, cardinality, response and allocation budgets. Use checked arithmetic | Boundary cases at zero, limit and limit plus one. Verify both early rejection and next-request success |
| Allocate deliberately | Preallocate worker slots, queues and common scratch buffers at startup. Use capped arenas for variable-size requests and artifacts. Give long-lived caches and background tasks separate budgets | Allocation-failure injection, zero outstanding resources after cancellation, per-phase peak bytes and reload soak |
| Make control flow inspectable | Encode lease, transaction, revision and delivery lifecycles as tagged states with exhaustive transitions. Keep orchestration in one place and pure calculations in helpers | State diagrams in the responsible module, invalid-transition tests and paired acquisition/release checks |
| Use explicit representations | Distinct ID types for roles, sources, columns, revisions and leases. Fixed-width integers for durable values, usize for indexing. Include units in field names. No implicit wall-clock or random dependency inside planning | Stable serialized fixtures on different architectures and deterministic plan hashes across process restarts |
| Reduce boundary crossings | Batch complete units of work. Model DB round trips, memory copies and output bandwidth before optimizing the parser | Compare single-root, nested and batched workloads against an equivalent SQL baseline |
| Test failure and recovery deterministically | Inject clock, PRNG, I/O completions, DB outcomes and publication notifications at the outer boundary. Run the same transition code with fake and real adapters | A saved seed plus version and input trace reproduces the failure. Once faults cease, accepted work finishes or is explicitly cancelled |

**Limits of the analogy.** TigerBeetle controls its storage engine and replication. Here PostgreSQL owns durability, locks and transaction ordering. Do not build consensus, a storage engine or a replacement TLS stack. Variable GraphQL documents make a universal ban on allocation after startup costly. Require a provable upper bound and observable exhaustion instead. A simulated DB cannot prove SQL semantics. Keep real PostgreSQL tests for RLS, constraints, triggers, isolation and query plans. Deterministic replay targets the engine decisions surrounding I/O.

### Resource ownership

| Lifetime | Owned values | Release rule |
|---|---|---|
| Process | Configuration, workers, pool capacity, queues, telemetry buffers | Stop admission, drain to deadline, cancel remaining work, join workers, close handles |
| Generation | Catalog, policy, schema, compiled operation templates | Free after last request, cache and delivery pin. Never borrow an import buffer |
| Request | Document, variables, claims, plan, scratch, materialized result | Bound bytes and release on success, rejection, cancellation and allocation error. Explicitly transfer result ownership to embedding callers |
| Lease | Connection, transaction, prepared state, cancellation generation | One borrower, one release, no outstanding cancellation. Quarantine on uncertain state |
| Effect delivery | Intent, attempt ID and leased event | Never retain request memory. Copy the minimum needed and release on expiry, stop or disconnect |

Budget peak memory as fixed runtime plus all resident generations, worker scratch and request arenas, libpq result buffers, queues, caches and exporter buffers. Treat allocations outside Zig separately. Check configured maxima against the process budget at startup. Reject oversized results before allocating an unbounded buffer. A SQL limit on rows cannot bound the size of a single JSON cell.

### First deterministic simulator

Start with the pool and transaction lifecycle, then add generation swaps and event leases. The driver consumes a seed, a catalog digest, an initial resource configuration and a sequence of typed completions. Inject checkout expiry, connection failure, late cancellation, failed rollback, lost commit response, stale publication notification, worker death and slow sinks. Log logical time and state transitions without payloads. Shrink failures by removing steps, retain the smallest trace as a regression fixture, and validate against a real integration scenario.

- **Safety** — one active borrower per connection, every response tied to one revision, no old cancellation touches a later borrower, and no uncommitted event escapes.
- **Liveness** — after recovery, queued work progresses within its deadline, old generations retire, leases return or close and an independent client receives service.
- **Independence** — the oracle tracks resource conservation and expected effects independently of the implementation. Run both success and failure paths through identical transition code.

## Agent-accessible engineering contract

The CLI, embedded API and operator console should be generated or tested against the same versioned command descriptions. A description includes inputs, outputs, permissions, preconditions, effects, limits, pagination and stable diagnostic codes. Coverage requires every operator action to be addressable without a browser. Shell text and model prompts are adapters.

For existing deployments, run the offline importer once after choosing isolation. Keep its report with the migration evidence. A proposed edit flow uses an explicit project target and a revision from discovery. These commands illustrate the intended contract and are not implemented.

~~~sh
pg-gql describe --role member --resource tasks --fields operations,relationships --json
pg-gql plan --project ./project --patch add-priority.json --base "$revision" --json
pg-gql test --candidate "$digest" --select affected --json
pg-gql apply --candidate "$digest" --if-revision "$revision" --json
~~~

For example, adding a nullable priority column and exposing it to the member role produces a scoped plan. A data-only user cannot retrieve operator-only diffs. The example uses abbreviated identifiers for readability.

~~~json
{
  "format": 1,
  "base": "r41",
  "candidate": "sha256:…",
  "changes": [
    {"kind":"column.add","path":"db.public.tasks.priority","nullable":true,"type":"integer"},
    {"kind":"select.grant","path":"roles.member.tasks.priority"}
  ],
  "impact": {"roles":["member"],"breaking":[],"operations":["ListTasks"]},
  "checks": ["ddl.lock_budget","role.member.read","role.guest.denied"],
  "transaction": "expand_then_publish",
  "diagnostics": []
}
~~~

The actual digest covers normalized changes, ordered migration checksums, dependency fingerprints, standard revision and compiler version. A plan created for a different source, revision or policy fails to apply. A stale base yields a machine-readable conflict with just the changed paths. Idempotent reapplication returns the existing receipt when the target is already active. SQL changes are explicit reviewable artifacts. A dry run validates DDL on a disposable clone where needed. Never promise rollback of arbitrary SQL or external effects.

Prefer path-scoped queries, page tokens tied to a revision, stable field IDs, requestable detail levels and compact JSON over shipping the entire SDL. Example diagnostics include code, path, expected type, actual type, remediation and affected objects. Model-driven tools may cache descriptions by project, revision and effective permissions. Success is measured by task completion and total tokens including failed attempts. No LLM is required for execution, validation or impact analysis.
