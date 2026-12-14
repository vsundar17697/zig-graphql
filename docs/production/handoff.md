# Execution handoff

**2026-12-14 · G3 · Next: G3.14**

**State.** Branch `g0/baseline`, local only. Verified: G0.01–G0.03, G0.07, G0.10, G1.01–G1.13, G2.01–G2.05, G2.07–G2.13, G3.01–G3.05, G3.08–G3.12, G3.15–G3.23. Partial: G0.04, G0.05 (no CI), G0.08 ([baseline](performance.md) on a shared host). G1 cannot close before G0, and has no rehearsed rollback.

**Blockers.** Push not authorized (CI). G0.06, and with it G0.09, needs permission to fetch Todo (learn-graphql da7eeb0) and UW Flow (fa9f11d) sources.

**Next action.** G3.14: `test/soak/rehearsal.py` (release build, own `--prefix`); it needs a passing 24-hour run and a named incident owner. G3.13 is Partial: only the SQL editor is missing (design: a loopback `pg-gql` runner that writes a migration and runs it with the DDL role; the server keeps none). G3.07 lacks validation webhooks (with timeout), logical model permission import and UW Flow (G0.09). G3.06 is Partial until the user allows pulling a PostGIS image. The G2 exit and G2.06 stay open until Todo (G0.06).

**Verify.** Commit first: `verify-clean.sh` tests HEAD. `docker compose -p pggql-verify up -d --wait && ./scripts/verify-clean.sh`; `python3 test/replay/replay.py`; `python3 test/corpus/tenants.py`; `python3 test/import/import_e2e.py`; `python3 test/cli/cli_e2e.py`; `python3 test/cli/scaffold_e2e.py`; `python3 test/cli/isolation_e2e.py`; `python3 test/cli/tenant_isolation_e2e.py`; `python3 test/cli/openapi_e2e.py`; `python3 test/cli/standard_e2e.py`; `python3 test/cli/dev_e2e.py`; `python3 test/http/graphql_http_e2e.py`; `python3 test/schema/schema_e2e.py`; `python3 test/schema/schema_compare.py`; `python3 test/query/query_compare.py`; `python3 test/query/query_calls.py`; `python3 test/mutation/mutation_compare.py`; `python3 test/mutation/surface_compare.py`; `python3 test/scalar/scalar_compare.py`; `python3 test/function/function_compare.py`; `python3 test/import/database_logic_e2e.py`; `python3 test/http/auth_e2e.py`; `python3 test/permission/permission_compare.py`; `python3 test/permission/controls_e2e.py`; `python3 test/http/telemetry_e2e.py`; `python3 test/http/pages_e2e.py`; `python3 test/http/global_ids_e2e.py`; `python3 test/cli/migrations_e2e.py`; `npm --prefix console test`.

**Jobs.** None. Return to [MISSION.md](../../MISSION.md) on resume.
