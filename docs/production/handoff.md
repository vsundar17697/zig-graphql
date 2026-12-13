# Execution handoff

**2026-12-13 · G1 · G1.02 · Partial**

**State.** Branch `g0/baseline`, local only. Verified: G1.01, G1.03, G1.06. Partial: G0.04, G0.05 (no CI), G1.02 (no C writes or cross-adapter write proof), G1.04 (row budget, request deadline, libpq buffering), G1.05 (no exporter). Run `scripts/verify-clean.sh` for current proof; see [journal](journal.md).

**Blockers.** Push not authorized (CI, G0 closure). G0.06 needs permission to fetch Todo (learn-graphql da7eeb0) and UW Flow (fa9f11d) sources.

**Next action.** G1.02: add a session-bound mutation to the C ABI over `engine.planWrite` and compare writes and denials in test/integration/session_test.zig. Then G1.04 remainder, G1.07 simulator, G1.08 embedded API.

**Verify.** `docker compose -p pggql-verify up -d --wait && ./scripts/verify-clean.sh`; `python3 test/replay/replay.py`.

**Jobs.** None. Return to [MISSION.md](../../MISSION.md) on resume.
