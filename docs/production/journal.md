# Project journal

## 2026-12-13

| Type | Finding | Lesson | Link | Work |
|---|---|---|---|---|
| Evidence | The real pool and runMutation run against a fake database and clock: 300 seeds, ten fault classes, clock jumps, abandoned transactions, duplicate releases; a cancelled waiter is a threaded test. Planted bugs (dirty reuse, no release guard, lost COMMIT as rejected) each fail. A second release now does nothing. No trace shrinking; reads, generations and events are not simulated | Count resources and writes in the fake, never from the pool. | ../../test/sim/pool_transaction.zig | G1.07 |
| Evidence | One request deadline covers pool wait through the last database answer (a deadline at COMMIT is CommitUnknown), one row budget spans root fields, and PostgreSQL withholds oversized results. Limit and limit+1 pass for nesting, expansion, roots, rows and bytes; the next request succeeds. C has a statement timeout, no call deadline (G1.08). macOS PG16 only | Wrap only the final SELECT: a data-modifying CTE must stay top level. | ../../test/integration/recovery_test.zig | G1.04 |
| Evidence | HTTP and the C library give one role the same reads, writes, resulting rows and denials; Zig and C writes match; forged joins are replaced; a denied second root stops the first. Passes locally, CI not run | Self-review found the C loader ignoring tracked tables and names: metadata now compiles only through `engine.compileProject`. | ../../test/integration/snapshot_e2e.py | G1.02 |
| Evidence | `pg_gql.engine` is now the shared planner. Zig and C bound to one role return the HTTP replay rows and refuse the same documents, and a hidden sort key is refused. Open: C has no writes, so write parity is HTTP and Zig only and untested across adapters | Bind a session before planning; raw calls stay trusted. | ../../test/integration/session_test.zig | G1.02 |
| Evidence | HTTP now lowers, authorizes and renders every root before a lease; plan errors are returned with the database unreachable. One denial now matches v2: the whole request fails. Open: no shared session facade, and the C ABI and Zig exports still run unauthorized | Behavior change: an invalid root no longer yields partial data. | ../../test/integration/snapshot_e2e.py | G1.02 |
| Evidence | Failing each allocation in turn in reads, batches, mutations, connections and the C ABI, plus server cancellation, leaves no leaks. Fixed leaked result arenas in run.zig and a lost result at C handle allocation | Sweep every new owner with `FailingAllocator`. | ../../test/integration/ownership_test.zig | G1.06 |
| Evidence | Nesting, expansion, root-field, pool-wait, statement-time and result-byte limits pass with the next request succeeding. Open: row budget, one request-wide deadline, and libpq buffers a result before the byte check | Count expanded selections, not document bytes. | ../../test/integration/snapshot_e2e.py | G1.04 |
| Evidence | Server log checked for markers across FK failure, trigger NOTICE/WARNING, bad headers and HTTP 200 errors: none leaked, trace id and SQLSTATE present. No telemetry exporter exists, so the exporter-outage case is open | Log fixed vocabularies, never libpq messages. | ../../test/integration/snapshot_e2e.py | G1.05 |
| Evidence | Injected deferred-commit rejection, backend kill in statement and at COMMIT (CommitUnknown), failed rollback, dirty lease and an allocation-failure sweep pass on PG16 locally. CI not run | Nothing may allocate after COMMIT. Pool reuses only idle connections. | ../../test/integration/recovery_test.zig | G1.03 |
| Evidence | Startup matrix, listener isolation, CORS, dev-mode host check, exposed-management auth and TLS wrong-host pass locally (e2e, `scripts/tls-test.sh`, 209 unit tests). CI not run | Behavior changed: loopback default, dev mode is explicit, connector routes moved to the management port. | ../../test/integration/snapshot_e2e.py | G1.01 |
| Evidence | Clean clone passed the whole local gate at c284274 (macOS ARM64, Zig 0.17.1): 205 unit, 56 integration, C consumer, snapshot workflow, TLS 1.2/1.3, console build and lint. CI on Linux x86-64 not run: push not authorized. HTTP audit skipped | Run `scripts/verify-clean.sh`. Commit before claiming reproducibility. | ../../scripts/verify-clean.sh | G0.04 |
| Evidence | Replay of 25 pinned requests against v2.50.3 at 6269027: 11 match, 14 recorded differences. A tampered golden fails. CI job added, not yet run | Any response drift fails. Review `expected.json` before recording. | ../../test/replay/expected.json | G0.05 |
| Evidence | v2 omits role relationships unless granted here; pg-gql derives extra array relationships, lacks update_many, and returns unstructured errors | Importer must grant relationships explicitly. | ../../test/replay/expected.json | G3.07 |
| Decision | CRUD first, workflows on the horizon | Build on app-owned commands. Include functional tests for transitions, guards, failures and recovery. | horizon.md | G1.10 |
| Decision | Keep streaming and analytics independent | Exclude live queries, subscriptions, warehouses and OLAP. Flag dependencies during import. | parity.md | G4.09 |
| Decision | One standard for every project | Convert external projects once. Enforce the same rules for all callers. No runtime compatibility flags. | standards.md | G2.12 |
| Decision | Isolation is permanent per project | Select once at setup. Derive migration targets from the locked model. Reject changes even on restore. | tenancy.md | G2.11 |
| Decision | Public names stay stable across tenants | Pin storage from verified membership. Translate source roots during migration. | tenancy.md | G1.13 |
| Decision | REST and GraphQL share operations | Bind either API to a typed handler. Convert v2 REST routes once. | api.md | G1.12 |
| Decision | Migrate Relay clients | Share IDs and cursor pages. Check existing clients for schema dependencies before cutover. | api.md | G4.04 |
| Decision | The application owns the executable | Copy editable feature source. Pin the engine. Test business logic in process. | foundation.md | G1.09 |
| Evidence | Three reads matched Hasura | Compare errors and schemas too. Four other probes differed. | review.md | G0.03 |
| Evidence | Zig 0.17.1 builds on both ARM64 hosts | The stock runner works. Test the packaged source to catch missing files. | review.md | G0.01 |
| Evidence | All 56 PostgreSQL tests passed | The fixture runs elevated. Repeat under least privilege before release. | review.md | G0.02 |
| Evidence | HTTP audit raised one warning | Pin v2 and GraphQL-over-HTTP status expectations separately. | review.md | G0.05 |
| Evidence | A fixture key appeared in a DB log | Record SQLSTATE and trace ID. Drop raw database details. | review.md | G1.05 |
| Evidence | Signed Todo CRUD works in pilot replays | Keep source operations as fixtures. Limit certification to transactional operations. | ../hasura-todo-pilot.md | G4.06 |
| Evidence | Explicit tracking unblocked UW Flow | A reduced query misses full-text search and tracked functions. | ../hasura-uwflow-pilot.md | G3.07 |
| Decision | Use Hasura v2 as a capability baseline | Migrate metadata and client contracts. Build native tools. Skip DDN. | parity.md | G2.01 |
| Decision | PostgreSQL first | Keep libpq behind a Zig adapter. Extract new abstractions with a second backend. | ../decisions/0016-adopt-libpq.md | G7.01 |
| Decision | Keep database events | Exclude cron and one-off scheduling. Report every excluded import path. | parity.md | G5.04 |
| Decision | Agents use the same controls | Expose typed commands and compact diffs. Developers choose authority. | architecture.md | G2.05 |
| Principle | One planner for every caller | Bind identity, revision and policy before taking a database lease. | architecture.md | G1.02 |
| Principle | Bound work before allocating | Cap expansion, memory, DB time and output independently. | architecture.md | G1.04 |
| Principle | Make faults reproducible | Inject time and I/O. Save the seed. Verify recovery with real PostgreSQL. | architecture.md | G1.07 |
| Principle | Treat uncertain commits explicitly | Never retry a write just because its response was lost. | architecture.md | G1.03 |
