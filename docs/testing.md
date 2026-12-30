# What is tested

Set 29 December 2026. By what could go wrong, with where it is looked for. *Each
change* is every pull request; the rest is said. The last table is what is missing.

| What could go wrong | How it is looked for | When |
|---|---|---|
| **A wrong answer** | Unit tests; every kind of query, write and type against SQL by hand or Hasura v2 ([`query_compare.py`](../test/query/query_compare.py), [`mutation_compare.py`](../test/mutation/mutation_compare.py), [`scalar_compare.py`](../test/scalar/scalar_compare.py)); every operator on every type of column ([`type_compare.py`](../test/query/type_compare.py)), joins of every kind ([`join_compare.py`](../test/query/join_compare.py)), write filters and keys of every type ([`write_compare.py`](../test/query/write_compare.py)), shapes PostgreSQL cannot write by itself ([`shape_compare.py`](../test/query/shape_compare.py)), refusals ([`error_compare.py`](../test/query/error_compare.py)) and 2,000 random queries ([`random_compare.py`](../test/query/random_compare.py)), all against v2; two whole applications on both engines ([`photos_test.py`](../test/app/photos_test.py), [`uwflow_app.py`](../test/corpus/uwflow_app.py)) | Each change |
| **Rows shown to the wrong person** | Every rule against v2 ([`permission_compare.py`](../test/permission/permission_compare.py)), with every operator on every type ([`rule_compare.py`](../test/permission/rule_compare.py)); attempts to learn a hidden value by filter, order or distance ([`extensions_e2e.py`](../test/types/extensions_e2e.py)); random queries to two databases that differ only in what a role may not see, answered alike ([`hidden_e2e.py`](../test/permission/hidden_e2e.py)); rules taken out on purpose, to see a test fail | Each change; the last by hand, when a rule is added |
| **One tenant reaching another** | [`shared_rows_e2e.py`](../test/cli/shared_rows_e2e.py), [`shared_effects_e2e.py`](../test/event/shared_effects_e2e.py), [`tenant_isolation_e2e.py`](../test/cli/tenant_isolation_e2e.py), [`isolation_e2e.py`](../test/cli/isolation_e2e.py) | Each change |
| **A false identity** | Forged, expired and foreign tokens ([`auth_e2e.py`](../test/http/auth_e2e.py)); real sign-in servers run locally ([`providers_e2e.py`](../test/http/providers_e2e.py)) | Each change |
| **Hostile input** | Limits on size, depth and cost ([`limits_e2e.py`](../test/operations/limits_e2e.py), [`controls_e2e.py`](../test/permission/controls_e2e.py)); fuzzing guided by coverage | Each change |
| **Lost or doubled writes and events** | [`delivery_e2e.py`](../test/event/delivery_e2e.py), [`exit_e2e.py`](../test/event/exit_e2e.py), a write cut off at every step ([`trips_e2e.py`](../test/mutation/trips_e2e.py)), simulated pool and transaction faults | Each change |
| **PostgreSQL away, slow or replaced** | Restarts, failover, lag and a pooler between ([`replica_e2e.py`](../test/operations/replica_e2e.py), [`recovery_e2e.py`](../test/cli/recovery_e2e.py), [`pooler_e2e.py`](../test/operations/pooler_e2e.py)); busy told from hung ([`ready_e2e.py`](../test/operations/ready_e2e.py)) | Each change |
| **Redis away, hung or tampered with** | [`shared_cache_e2e.py`](../test/operations/shared_cache_e2e.py) | Each change |
| **Slower than before** | Four sets of loads, beside the build it changes ([`compare.py`](../test/perf/compare.py)): an application, locations, documents, shared tenants | Each change to the server |
| **Slower than v2** | [`baseline.py`](../test/perf/baseline.py), [`photos.py`](../test/perf/photos.py), [`places.py`](../test/perf/places.py) | Mondays |
| **Fails after hours** | Queries, writes and 260 subscriptions checked against the database, with restarts ([`rehearsal.py`](../test/soak/rehearsal.py)) | By hand, and before a release |
| **A very large schema** | A thousand tables ([`large_e2e.py`](../test/schema/large_e2e.py)) | Each change |
| **A bad upgrade** | Up, back and up again under load on Kubernetes ([`kubernetes_e2e.py`](../test/operations/kubernetes_e2e.py)); the archive and image started ([`release_e2e.py`](../test/operations/release_e2e.py), [`container_e2e.py`](../test/operations/container_e2e.py)) | Each change to packaging, and each release |
| **A console that does not work** | Every page in a browser, by keyboard, narrow, light and dark, with `axe` ([`console_e2e.py`](../test/operations/console_e2e.py)) | Each change |
| **Another PostgreSQL** | 16 in full; integration tests and eleven suites on 18 and 19, and on 17 with the oldest libpq that will do, 14 | Each change |
| | Every suite on 17, 18 and 19, with the PostGIS and pgvector made for each ([`versions.yml`](../.github/workflows/versions.yml)) | Sundays |
| **Another system** | Unit tests on macOS; the archive and image on ARM | Nightly; when packaging changes |

## Not tested

| Missing | What it would take |
|---|---|
| Real traffic | A two-week pilot ([roadmap](roadmap.md#proof)) |
| A look by somebody else | An outside security review |
| 24 hours on the current build | A machine of the owner's; the longest run since subscriptions were added is an hour |
| A database of hundreds of gigabytes | [`large.py`](../test/perf/large.py) reads and writes 12 GB of 82 million rows on 3 GB of memory by hand, and a tenth of that for each change. The engine sends one statement whatever the size, so past that this tests your indexes and disks more than it |
| A network between server and database | Every figure is from one machine |

## Run a suite

`zig build test` needs nothing else. `zig build test-integration` uses the PostgreSQL of
`docker compose up -d --wait`. The Python suites run from the root of the repository after
`zig build`, as `python3 test/<folder>/<suite>.py`, with Python 3.10 or later and Docker.
`python3 scripts/run-suites.py` runs them all, or those of the folders you name, and lists
what failed. It finds a new suite by its name: `*_e2e.py`, `*_compare.py` or `*_calls.py`.

- `test/integration/snapshot_e2e.py` needs `psql` on the path and a user that may create
  databases. CI also runs the `graphql-http` audit through it. To do the same, install
  `graphql-http@1.22.4` and `graphql@16.15.0` in a temporary npm prefix and name it in
  `PGGQL_TEST_HTTP_AUDIT_PREFIX`. Audit errors fail the run; recommendations are only reported.
