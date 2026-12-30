# Decisions, and the tests that hold them

One file for each decision that a later reader could ask "why?" about: what was
chosen, what was not and why, its limits, and its tests.

**The rule.** A change that decides something is not finished until its record is
here, its *Tests* section says which test proves each claim, and its line is in the
table below. A decision that changes gets a new record, and the old line says
what replaced it. CI runs `python3 docs/decisions/check.py`, which fails when a
record has no line, a record from 0037 on has no *Tests* section, or a test it
names does not exist. What was measured on the way goes to the
[journal](../production/journal.md).

Still to be made before 1.0: [twelve, each with its choices](open.md).

| | Decision | Tests |
|---|---|---|
| [0001](0001-native-postgres-wire-protocol.md) | Native Postgres wire protocol instead of libpq | Superseded by 0016 |
| [0002](0002-scram-auth-not-md5.md) | SCRAM-SHA-256 auth, not MD5 | Superseded by 0016 |
| [0003](0003-json-shaping-sql-in-generator.md) | JSON-shaping SQL in the generator | `test/query/query_compare.py`, `src/sql_gen/render.zig` |
| [0004](0004-schema-reconciliation-runtime-validation.md) | Schema reconciliation via runtime validation | `src/query_builder/validate.zig` |
| [0005](0005-query-response-array-of-rowsets.md) | `executor.run` returns an array of RowSets, not a bare RowSet | `src/executor/run.zig` |
| [0006](0006-relationship-naming-stopgap.md) | Relationship naming: stopgap for milestone 2, hard gate for milestone 4 | Superseded by 0012 |
| [0007](0007-sql-gen-honors-query-relationships.md) | `sql_gen` resolves relationships from `query.relationships` first | `src/sql_gen/ir_to_sql.zig` |
| [0008](0008-aggregate-rendering.md) | Aggregates render via a `RowSetQuery` sibling node, single-pass | `test/query/query_compare.py`, `src/sql_gen/render.zig` |
| [0009](0009-query-variables.md) | Query variables: reuse existing parameterization, N sequential executions | `src/executor/run.zig` |
| [0010](0010-mutation-procedure-naming.md) | Mutation procedure naming, argument surface, and insertability policy | `test/mutation/surface_compare.py` |
| [0011](0011-mutation-transactions.md) | Mutation SQL shape, missing-row semantics, and transaction handling | `test/mutation/mutation_compare.py` |
| [0012](0012-permanent-relationship-naming.md) | Permanent relationship naming (supersedes 0006) | `test/schema/schema_compare.py`, `src/schema/introspect.zig` |
| [0013](0013-graphql-type-system.md) | GraphQL type system as a cached derived artifact; SDL naming and Gate 2 | `test/schema/schema_compare.py` |
| [0014](0014-graphql-post-endpoint.md) | `/graphql` as a post-processing envelope over the existing NDC pipeline | `test/http/graphql_http_e2e.py` |
| [0015](0015-connection-pool.md) | Connection pool: fixed-size, served in turn, lazy invalidation | `src/pg_wire/pool.zig`, `test/operations/pooler_e2e.py` |
| [0016](0016-adopt-libpq.md) | Adopt libpq for Postgres communication (supersedes 0001) | Every end-to-end suite |
| [0017](0017-connections-wait-off-workers.md) | Connections wait off the workers | Superseded by 0054 |
| [0018](0018-actions-are-declared-http-operations.md) | Actions are declared HTTP operations | `test/mutation/action_compare.py` |
| [0019](0019-remote-schemas-are-pinned-snapshots.md) | Remote schemas are pinned snapshots | `test/remote/remote_schema_e2e.py` |
| [0020](0020-remote-joins-run-after-the-rows.md) | Remote joins run after the rows | `test/remote/join_compare.py` |
| [0021](0021-events-are-captured-by-migrated-triggers.md) | Events are captured by triggers a migration installs | `test/event/capture_e2e.py` |
| [0022](0022-events-are-delivered-at-least-once.md) | Events are delivered at least once, under one ID | `test/event/delivery_e2e.py` |
| [0023](0023-effects-keep-their-tenant.md) | An effect keeps its tenant, and is sent only from where it is placed | `test/event/tenant_effects_e2e.py` |
| [0024](0024-one-budget-in-the-database.md) | A role's request budget is a row of the database | `test/operations/limits_e2e.py` |
| [0025](0025-cached-answers.md) | Cached answers are asked for, keyed by everything, and bounded | `test/operations/cache_e2e.py` |
| [0026](0026-queries-read-a-replica-that-keeps-up.md) | Queries read a replica that keeps up | `test/operations/replica_e2e.py` |
| [0027](0027-operators-have-scopes-and-changes-a-record.md) | Operators have scopes, and every change has a record | `test/operations/operators_e2e.py` |
| [0028](0028-one-replacement-and-native-controls.md) | One replacement of the metadata, and native control calls | `test/operations/control_e2e.py` |
| [0029](0029-replicas-follow-the-published-revision.md) | Replicas follow the published revision | `test/operations/sync_e2e.py` |
| [0030](0030-failover-and-idle-connections.md) | An older timeline is refused, and idle connections are given back | `test/cli/recovery_e2e.py`, `test/operations/replica_e2e.py` |
| [0031](0031-console-sql-runs-where-the-migrations-are.md) | The console's SQL runs where the migrations are | `test/cli/sql_e2e.py` |
| [0032](0032-declared-names-and-public-roles-in-a-tenant.md) | Declared names and public roles in a tenant | `test/cli/tenant_isolation_e2e.py` |
| [0033](0033-members-from-the-applications-table.md) | Members from the application's table | `src/tenancy/root.zig`, `test/cli/shared_rows_e2e.py` |
| [0034](0034-subscriptions-are-queries-read-again.md) | Subscriptions are queries read again | `test/http/subscriptions_e2e.py` |
| [0035](0035-metadata-changes-by-name.md) | Metadata is changed a part at a time, by name | `src/schema/edit.zig`, `test/operations/control_e2e.py` |
| [0036](0036-streams-follow-a-cursor.md) | Streams follow a cursor | `test/http/streams_e2e.py`, `test/http/stream_compare.py` |
| [0037](0037-tenants-may-share-tables.md) | Tenants may share tables | `test/cli/shared_rows_e2e.py` |
| [0038](0038-extensions-are-declared.md) | Extensions are declared, and only name what PostgreSQL has | `test/types/extensions_e2e.py` |
| [0039](0039-a-shared-cache-is-optional.md) | A shared cache is optional, and trusted with nothing | `test/operations/shared_cache_e2e.py`, `test/cli/shared_rows_e2e.py`, `src/http_server/shared_cache.zig` |
| [0040](0040-a-recommended-use-has-a-test.md) | A recommended use has a test | `test/perf/uses.py`, `test/schema/large_e2e.py` |
| [0041](0041-postgis-is-native.md) | Location needs no setting up | `test/types/extensions_e2e.py`, `test/perf/places.py` |
| [0042](0042-failing-tells-nothing.md) | A query that fails tells nothing of a hidden row | `test/permission/hidden_e2e.py`, `test/cli/shared_rows_e2e.py` |
| [0043](0043-repeated-writes-are-prepared.md) | Writes that repeat are prepared | `test/mutation/kept_writes_e2e.py`, `test/operations/pooler_e2e.py` |
| [0044](0044-shared-tenants-have-their-own-effects.md) | Events and calls of tenants that share tables are named by the row and the caller | `test/event/shared_effects_e2e.py` |
| [0045](0045-a-busy-server-is-ready.md) | A busy server is ready | `test/operations/ready_e2e.py`, `src/pg_wire/pool.zig` |
| [0046](0046-a-link-may-repeat-a-preset.md) | A link may repeat what the role presets, and nothing else | `test/cli/shared_rows_e2e.py`, `test/mutation/mutation_compare.py` |
| [0047](0047-one-plan-for-tenants-of-all-sizes.md) | One plan for tenants of all sizes, unless told otherwise | `test/perf/large.py` |
| [0048](0048-public-tenants-are-named-by-the-visitor.md) | Public tenants are named by the visitor and listed by the application | `test/cli/shared_rows_e2e.py` |
| [0049](0049-refusals-say-what-and-where.md) | A refusal says what is wrong and where, in v2's words | `test/query/error_compare.py`, `test/http/auth_e2e.py`, `src/graphql_types/validate_test.zig` |
| [0050](0050-rules-take-what-filters-take.md) | A rule takes what a filter takes, and is read once | `test/permission/rule_compare.py`, `src/engine/rules_test.zig`, `src/importer/convert_test.zig` |
| [0051](0051-rows-in-rows-come-bare.md) | Rows in rows come bare, and any name may be asked for | `test/query/shape_compare.py`, `src/graphql_schema/shape.zig` |
| [0052](0052-one-way-to-say-each-thing.md) | One way to say each thing | `test/cli/standard_e2e.py`, `test/integration/snapshot_e2e.py` |
| [0053](0053-a-write-takes-two-trips.md) | A write takes two trips to PostgreSQL | `test/mutation/trips_e2e.py`, `test/integration/connection_test.zig` |
| [0054](0054-who-waits-gives-up-its-place.md) | Who waits for somebody outside gives up its place | `test/http/connections_e2e.py`, `src/http_transport/crew.zig` |
| [0055](0055-no-json-is-too-deep.md) | No JSON is too deep | `test/http/deep_json_e2e.py`, `src/json/root.zig` |
| [0056](0056-names-that-graphql-does-not-have.md) | Names that GraphQL does not have are refused or left out, aloud | `test/schema/names_e2e.py`, `src/graphql_schema/derived_test.zig` |
