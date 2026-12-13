# Execution handoff

**2026-12-13 · G0/G2 · Next: G2.01**

**State.** Branch `g0/baseline`, local only. Verified: G0.01–G0.03, G0.07, G0.10, G1.01–G1.13. Partial: G0.04, G0.05 (no CI), G0.08 ([baseline](performance.md) on a shared host). G1 cannot close before G0, and has no rehearsed rollback.

**Blockers.** Push not authorized (CI). G0.06, and with it G0.09, needs permission to fetch Todo (learn-graphql da7eeb0) and UW Flow (fa9f11d) sources.

**Next action.** G2.01 v2 import: JSON and split YAML, classify every path, block unsupported; start from [the tenant corpus](../../test/corpus/tenants/v2-metadata.json). Then G2.02.

**Verify.** `docker compose -p pggql-verify up -d --wait && ./scripts/verify-clean.sh`; `python3 test/replay/replay.py`; `python3 test/corpus/tenants.py`.

**Jobs.** None. Return to [MISSION.md](../../MISSION.md) on resume.
