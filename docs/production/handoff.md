# Execution handoff

**2026-12-13 · G1 · G1.07 · Next**

**State.** Branch `g0/baseline`, local only. Verified: G1.01, G1.02, G1.03, G1.04, G1.06. Partial: G0.04, G0.05 (no CI), G1.05 (no exporter). See [journal](journal.md).

**Blockers.** Push not authorized (CI, G0 closure). G0.06 needs permission to fetch Todo (learn-graphql da7eeb0) and UW Flow (fa9f11d) sources.

**Next action.** G1.07 simulator (seeded replay; clock advance, duplicate completions, cancelled borrower). Then G1.08 embedded API: ownership rules, C call deadline, two engines, concurrent callers, early shutdown.

**Verify.** `docker compose -p pggql-verify up -d --wait && ./scripts/verify-clean.sh`; `python3 test/replay/replay.py`.

**Jobs.** None. Return to [MISSION.md](../../MISSION.md) on resume.
