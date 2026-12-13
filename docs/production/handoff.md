# Execution handoff

**2026-12-13 · G1 · G1.08 · Next**

**State.** Branch `g0/baseline`, local only. Verified: G1.01–G1.04, G1.06, G1.07. Partial: G0.04, G0.05 (no CI), G1.05 (no exporter). See [journal](journal.md).

**Blockers.** Push not authorized (CI, G0 closure). G0.06 needs permission to fetch Todo (learn-graphql da7eeb0) and UW Flow (fa9f11d) sources.

**Next action.** G1.08 embedded API: publish ownership rules; C call deadline; external Zig and C programs run nested reads, filtered writes and denials; two engines, concurrent callers, early host shutdown.

**Verify.** `docker compose -p pggql-verify up -d --wait && ./scripts/verify-clean.sh`; `zig build sim`; `python3 test/replay/replay.py`.

**Jobs.** None. Return to [MISSION.md](../../MISSION.md) on resume.
