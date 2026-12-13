# Execution handoff

**2026-12-14 · G3 · Next: G3.04**

**State.** Branch `g0/baseline`, local only. Verified: G0.01–G0.03, G0.07, G0.10, G1.01–G1.13, G2.01–G2.05, G2.07–G2.13, G3.01, G3.03. Partial: G3.02 (write-role introspection). Partial: G0.04, G0.05 (no CI), G0.08 ([baseline](performance.md) on a shared host). G1 cannot close before G0, and has no rehearsed rollback.

**Blockers.** Push not authorized (CI). G0.06, and with it G0.09, needs permission to fetch Todo (learn-graphql da7eeb0) and UW Flow (fa9f11d) sources.

**Next action.** G3.04 query compiler: nested filters, ordering, distinct, search and aggregates against v2; database calls independent of parent count. The G2 exit is rehearsed on substitutes and stays open until Todo (G0.06), as does G2.06.

**Verify.** `docker compose -p pggql-verify up -d --wait && ./scripts/verify-clean.sh`; `python3 test/replay/replay.py`; `python3 test/corpus/tenants.py`; `python3 test/import/import_e2e.py`; `python3 test/cli/cli_e2e.py`; `python3 test/cli/scaffold_e2e.py`; `python3 test/cli/isolation_e2e.py`; `python3 test/cli/standard_e2e.py`; `python3 test/cli/dev_e2e.py`; `python3 test/http/graphql_http_e2e.py`; `python3 test/schema/schema_e2e.py`; `python3 test/schema/schema_compare.py`.

**Jobs.** None. Return to [MISSION.md](../../MISSION.md) on resume.
