# Execution handoff

**2026-12-13 · G1 · G1.02 · Active**

**State.** Branch `g0/baseline`, local only. Verified: G1.01, G1.03, G1.06. Partial: G0.04, G0.05 (no CI), G1.04 (row budget, request deadline, libpq buffering), G1.05 (no exporter). `scripts/verify-clean.sh` passed at 4340b85 (212 unit, 64 integration).

**Blockers.** Push not authorized (CI, G0 closure). G0.06 needs permission to fetch Todo (learn-graphql da7eeb0) and UW Flow (fa9f11d) sources.

**Next action.** G1.02: plan and authorize every root before a lease (src/http_server/graphql_route.zig), then one session-bound facade for HTTP, Zig and C. Then G1.07 simulator, G1.08 embedded API.

**Verify.** `docker compose -p pggql-verify up -d --wait && ./scripts/verify-clean.sh`; `python3 test/replay/replay.py`.

**Jobs.** None. Return to [MISSION.md](../../MISSION.md) on resume.
