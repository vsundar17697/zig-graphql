# Execution handoff

**2026-12-13 · G1 · G1.04 · Active**

**State.** Branch `g0/baseline`, local only. Verified: G1.01, G1.03. Partial: G0.04, G0.05 (no CI), G1.05 (no exporter yet). `scripts/verify-clean.sh` passed at 2702a5e (210 unit, 60 integration); replay 11 match, 14 known.

**Blockers.** Push not authorized (CI, G0 closure). G0.06 needs permission to fetch Todo (learn-graphql da7eeb0) and UW Flow (fa9f11d) sources.

**Next action.** G1.04 limits: parser depth, fragment expansion, plan size, rows, result bytes, pool wait, statement timeout. Then G1.06 allocator ownership (src/executor/run.zig, src/c_abi/root.zig), G1.02 session planner.

**Verify.** `docker compose -p pggql-verify up -d --wait && ./scripts/verify-clean.sh`; `python3 test/replay/replay.py`.

**Jobs.** None. Return to [MISSION.md](../../MISSION.md) on resume.
