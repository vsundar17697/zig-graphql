# Execution handoff

**2026-12-13 · G1 · G1.13 · Next**

**State.** Branch `g0/baseline`, local only. Verified: G1.01–G1.04, G1.06–G1.12. Partial: G0.04, G0.05 (no CI), G1.05 (no exporter). See [journal](journal.md).

**Blockers.** Push not authorized (CI, G0 closure). G0.06 needs permission to fetch Todo (learn-graphql da7eeb0) and UW Flow (fa9f11d) sources.

**Next action.** G1.13 tenant resolver per [tenancy](tenancy.md): every adapter pins a verified tenant and placement epoch; reject bad membership before checkout; test one-tenant project; spoofed header, ambiguous claim, suspended member, admin, unavailable directory. Then G1.05 exporter and outage case, then the G1 exit proof.

**Verify.** `docker compose -p pggql-verify up -d --wait && ./scripts/verify-clean.sh`; `python3 test/replay/replay.py`.

**Jobs.** None. Return to [MISSION.md](../../MISSION.md) on resume.
