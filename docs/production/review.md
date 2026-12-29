# Engineering review of pg-gql

13 December 2026 · Review baseline before the Zig upgrade in this change

**Kept as history.** Its release blockers are fixed. The current one is the [assessment of 29 December](assessment.md).

The working tree is a credible PostgreSQL compiler prototype. **Do not expose the default server to application traffic.** The strongest asset is the shared translation and SQL pipeline. The highest priority is making policy and resource bounds unavoidable wherever the engine runs.

## Tenant routing gap

[Catalog construction](../../src/schema/introspect.zig#L116) already supports custom collection names and stores the physical schema and table separately. Its fallback prefixes non-public schemas. [SQL rendering](../../src/sql_gen/render.zig#L386) uses a concrete schema. Use physical naming only during discovery and migration. Introduce a logical resource ID between the public name and the physical target. The [GraphQL handler](../../src/http_server/graphql_route.zig#L229) needs the [tenant binding](tenancy.md) before checkout. Renaming fields alone cannot isolate tenants.

## Evidence and limits

Reviewed the working copy of `pg-gql` based on `31d39f6`, including 49 modified and 20 untracked files before this review. The outer workspace has its own empty Git repository. The Hasura and connector checkouts are upstream references. In particular, the policies, JWT, metrics, snapshots and several tests are untracked. A checkout of HEAD alone cannot reproduce these findings. Preserve and review those files together before distributing a build.

| Check on macOS arm64 | Observed before migration |
|---|---|
| Zig 0.16.0 build, Debug and ReleaseSafe unit tests | Built. 205/205 passed in each mode |
| Disposable PostgreSQL 16, seeded integration suite | 56/56 passed. This fixture uses an elevated database role |
| Snapshot export, restart, migration and HTTP workflow | Passed, including the opt-in graphql-http 1.22.4 audit with graphql 16.15.0 |
| HTTP audit | 59 OK, one warning and zero errors. Variable coercion failure under application/graphql-response+json returned a different status from the audit's expected 400. Pin draft semantics separately from v2 |
| Console build and lint | Built. Three Fast Refresh warnings in badge, button and tabs. No browser regression suite in the package scripts |
| Packaging simulation | Copying only build.zig.zon paths and running tests failed on missing build_support/test_runner.zig. The Zig migration removes this dependency |
| Formatting | Initial check reported src/sql_gen/root.zig and test/integration/connection_test.zig |

These are local results. No external CI result, independent security assessment, production workload, full upstream conformance run or commercial edition was used. [Todo](../archive/hasura-todo-pilot.md) and [UW Flow](../archive/hasura-uwflow-pilot.md) are historical pilot reports. Their follow-up sections document more support than their opening tables. The earlier [comparison](../feature-comparison.md), [design](../archive/postgres-first-design.md), [roadmap](../archive/roadmap-v1.md) and workspace business brief predate important working-tree changes. The library and data engine are the product under review. Booking flows and payments are potential downstream consumers.

### Toolchain update verified during review

The project and CI now target [Zig 0.17.1](https://ziglang.org/download/index.json). The [0.17 release notes](https://ziglang.org/download/0.17.0/release-notes.html) describe the toolchain transition. The build translates a private libpq header and uses the stock test runner. The earlier distribution failure no longer reproduces. Checks on the upgraded project produced these results.

- macOS arm64 and Debian Linux arm64 builds from copies containing only manifest paths passed 205/205 unit tests each. Optimized safe mode on macOS passed 205/205.
- The two built-in fuzz targets completed over 200,000 runs each with LLVM. The PostgreSQL 16 suite passed 56/56 on macOS. The snapshot workflow, HTTP audit and seven Hasura comparisons produced the same outcomes as above.
- Formatting passed. The new CI configuration has not run remotely. Linux x86-64, TLS protocol jobs and live browser behavior were not rechecked in this review.

## Direct comparison

Run `zig build` followed by `python3 docs/production/compare.py` from the project root with local Docker images `postgres:16` and `hasura/graphql-engine:v2.50.3`. The [script](compare.py) creates its own network, containers, fixture password and loopback ports. Both engines use administrator access to the same two synthetic tables, with an album-to-artist relationship configured on Hasura. All comparison operations are reads. It prints observations, including mismatches, and exits on infrastructure failure. It is intentionally diagnostic.

| Case | Result |
|---|---|
| Ordered and limited albums | Same rows and order |
| Album by primary key with artist | Same title and artist |
| Aggregate wrapper with count and max | Both returned 3 and 3 |
| Direct count on the aggregate wrapper | Zig accepts a shorthand rejected by v2. The existing console uses it |
| Sorted mutation root names | Hasura exposes 14, Zig 12. Both update-many fields are missing |
| Subscription schema | Hasura exposes subscription_root. Zig reports null. Historical observation, excluded from current acceptance |
| Missing output field | Both reject. Only Hasura supplied the validation code and selection path in extensions |

Seven deliberately chosen comparisons cannot estimate a compatibility percentage. A data-only happy path conceals contract drift. Record differences as migration inputs and validate the canonical API independently. Test role SDL, errors, side effects and database state separately.

## Findings by priority

Line numbers identify the reviewed implementation. Changes to the toolchain can move them slightly. Each check below is required before the affected surface ships.

### P0 · release blockers

1. **The default listener can serve unrestricted data.** [main.zig L104–143](../../src/http_server/main.zig#L104) binds all interfaces and allows absent credentials. [admin_auth.zig L30–36](../../src/http_server/admin_auth.zig#L30) accepts a missing expected hash. [routes.zig L42–105](../../src/http_server/routes.zig#L42) dispatches GraphQL and raw connector requests. Declarations do require a secret, but a fresh configuration can have neither. Require an explicit production authentication mode, separate management credentials, allowlisted origins and verified remote DB TLS. Permit unprotected local development only on explicit loopback mode. Test the startup matrix and verify that public builds expose no raw connector routes.
2. **Authorization is a choice made by callers.** [graphql_route.zig L229–277](../../src/http_server/graphql_route.zig#L229) takes a lease before per-field lowering and policy. [C query L109–133](../../src/c_abi/root.zig#L109) lowers directly to unrestricted execution. [Zig exports](../../src/pg_gql.zig#L3) expose all layers. An embedded host is trusted, but currently must recreate HTTP semantics to serve users. Introduce a common session-bound engine facade and explicit trusted/raw package. Require identical allowed and denied outcomes via HTTP, Zig, C and REST. Invalid plans take zero leases.
3. **The database lease does not carry transaction certainty.** [mutation.zig L87–99](../../src/executor/mutation.zig#L87) drops a rollback error, commits and then performs fallible response allocation. [pool.zig L104–109, L179–197](../../src/pg_wire/pool.zig#L104) uses the original error class to decide reuse. A SQL error plus failed cleanup can leave an unusable lease eligible for reuse. Track transaction phase, discard on failed cleanup and require verified idle status. Distinguish rejection, known commit with response failure and uncertain commit. Inject each fault and verify the next borrower and final rows. Never auto-retry an ambiguous mutation.
4. **HTTP bounds stop short of end-to-end bounds.** The body cap in [routes.zig L156](../../src/http_server/routes.zig#L156) and depth check in [request.zig L135](../../src/graphql/request.zig#L135) are useful. [Recursive parsing](../../src/graphql/parser.zig#L133) precedes resolution. Fragment work, total selected nodes, SQL/result bytes and arena allocation need independent bounds. [Pool wait L157](../../src/pg_wire/pool.zig#L157) has no deadline. Statement timeout is optional. Use a monotonic request budget through DB completion, including socket failures, and validate recovery under saturation. The full JSON value can be materialized in libpq before Zig sees it, so bounding the final writer alone cannot bound memory.
5. **Logs can contain data.** [connection.zig around L375](../../src/pg_wire/connection.zig#L372) prints full database diagnostics. A fixture FK error printed its rejected key in this run. Default to SQLSTATE, category, stage, correlation and durations. Test synthetic marker absence from all logs, trace attributes, metrics, error messages and CLI output.

### P1 · correctness and maintainability

6. **GraphQL completion disagrees with the schema.** [type_system.zig L750–760](../../src/graphql_schema/type_system.zig#L750) declares non-null collection and aggregate roots. [envelope.zig L38–57](../../src/graphql_schema/envelope.zig#L38) nulls a failed field inside the data object regardless of that type. Implement completion from the response type and alias/index path, including mixed introspection, before adding remote values. Test error propagation to the nearest nullable ancestor, including data becoming null. Compare the [GraphQL specification](https://spec.graphql.org/September2025/#sec-Handling-Execution-Errors) and the pinned v2 response separately.
7. **Failure paths leak with long-lived allocators.** [run.zig L141–147 and L172–189](../../src/executor/run.zig#L141) allocates result arenas without error cleanup. [C ABI L124–133](../../src/c_abi/root.zig#L124) loses a completed result on handle allocation failure. HTTP's outer arena masks some costs. Add errdefer until ownership transfer, release the parsed result on C allocation failure and test allocation failures with a counting allocator, including mid-batch errors.
8. **Policy representation restricts v2 semantics.** [metadata.zig L7–43](../../src/schema/metadata.zig#L7) nests writes inside select. [roles.zig L15–32](../../src/engine/roles.zig) requires selection. [write_policy.zig L175–199](../../src/executor/write_policy.zig#L175) combines insert and update checks for conflict updates. Differentially test mutually different insert and update checks on both branches. Model independent operation grants, separate returning visibility and explicitly encode each branch before attempting general import.
9. **The snapshot freezes catalog rows only.** [snapshot.zig L5–34](../../src/schema/snapshot.zig#L5), [startup L155–190](../../src/http_server/main.zig#L155) and [readiness L110–121](../../src/http_server/routes.zig#L110) allow separately supplied policies and a ping without checking deployment revision or tracked column drift. Compile a content-addressed manifest and verify dependencies before readiness. A busy pool alone should not eject every healthy replica.
10. **The console cannot exercise the intended production contract.** [client.ts L29–57](../../console/src/lib/graphql/client.ts#L29) has no first-class session headers and parses JSON through JS numbers. [Paging L28–39](../../console/src/features/data-browser/use-collection-rows.ts#L28) sorts by one column and assumes the shorthand count. [Input conversion L97](../../console/src/features/data-browser/collection-model.ts#L97) conflates blank and null. Use a role-scoped resource description, full unique tie-breaker, lossless scalar editors and explicit omitted/null/empty controls. Test using a composite key and integer above JS's safe range.

### P2 · performance and engineering evidence

11. **Measure before specializing.** [Query execution L235–261](../../src/http_server/graphql_route.zig#L235) holds a lease across multiple roots and response work. [Variable batching](../../src/executor/run.zig#L150) prepares once but still makes one execution per binding. [main.zig L64–67](../../src/http_server/main.zig#L64) uses a debug allocator and [connection workers](../../src/http_server/main.zig#L262) occupy a worker during keep-alive waits. Profile DB calls, copies, pool occupancy and peak memory. Release leases before slow writes. Compare bounded blocking versus nonblocking libpq with the same workload before replacing the executor.
12. **Compatibility has no continuous scorecard.** Current [CI](../../.github/workflows/ci.yml) covers builds, tests, fuzz, live PostgreSQL and TLS. Add package consumption, external C linking, console tests, role-aware v2 replay, release-mode checks and reproducible performance baselines. Update stale milestone descriptions as each contract becomes real.

| Dimension | Judgment | Preserve |
|---|---|---|
| Security | Blocked | Signed JWT role membership checks, per-role introspection, server-owned joins in [select policy](../../src/executor/select_policy.zig#L118), parameter binding |
| Correctness | Partial | Field merging, coercion, cross-schema tracking, by-PK and bulk writes, transactional checks with real PostgreSQL tests |
| Performance | Unproven | SQL-side JSON shaping, prepared variable execution, bounded admission. No throughput or footprint claim yet |
| Maintainability | Promising with significant coupling | Separate Zig modules, pure schema builder, builder-vs-GraphQL SQL test and [libpq decision](../decisions/0016-adopt-libpq.md) |
| Operations | Pre-production | Health/readiness, [basic metrics](../../src/http_server/metrics.zig), connection deadlines and TLS CI fixtures |

[Return to the production plan](README.md)
