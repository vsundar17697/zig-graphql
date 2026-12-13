# Execution handoff

**2026-12-13 · G0/G2 · Next: G2.13**

**State.** Branch `g0/baseline`, local only. Verified: G0.01–G0.03, G0.07, G0.10, G1.01–G1.13, G2.01–G2.05, G2.07–G2.12. Partial: G0.04, G0.05 (no CI), G0.08 ([baseline](performance.md) on a shared host). G1 cannot close before G0, and has no rehearsed rollback.

**Blockers.** Push not authorized (CI). G0.06, and with it G0.09, needs permission to fetch Todo (learn-graphql da7eeb0) and UW Flow (fa9f11d) sources.

**Next action.** G2.13 standalone conversion: `pg-gql import` emits a standard project (`tenancy.json` included), client patches and the itemized report; it rebuilds without the importer; fresh and migrated equivalents have equal bundle hashes. Negative: wildcard grant, missing client, unsupported template, role expansion. Then the G2 exit rehearsal. G2.06 waits for the real Todo source (G0.06).

**Verify.** `docker compose -p pggql-verify up -d --wait && ./scripts/verify-clean.sh`; `python3 test/replay/replay.py`; `python3 test/corpus/tenants.py`; `python3 test/import/import_e2e.py`; `python3 test/cli/cli_e2e.py`; `python3 test/cli/scaffold_e2e.py`; `python3 test/cli/dev_e2e.py`.

**Jobs.** None. Return to [MISSION.md](../../MISSION.md) on resume.
