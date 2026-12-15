# Execution handoff

**2026-12-15 · G6 · Next: G3.14 soak result**

**State.** Branch `g0/baseline`, local only. Verified: G0.01–G0.03, G0.07, G0.10, G1.01–G1.13, G2.01–G2.05, G2.07–G2.13, G3.01–G3.05, G3.08–G3.13, G3.15–G3.23, G4.04, G4.05, G4.09, G5.01–G5.06 (G5 exit met), G6.01, G6.02, G6.03, G6.04, G6.06, G6.07, G6.09, G6.10 (all 57 suites at e208982). Partial: G3.14, G4.08 (needs certified clients), G0.04, G0.05 (no CI), G0.08 ([baseline](performance.md) on a shared host). G1 cannot close before G0, and has no rehearsed rollback.

**Blockers.** Push not authorized (CI). G0.06, and with it G0.09, G2.06, G4.06 and the G2 exit, needs permission to fetch Todo (learn-graphql da7eeb0) and UW Flow (fa9f11d). G3.06 needs permission to pull PostGIS.

**Next action.** G6.05 needs a real IdP and directory: images the user must allow; G6.08 needs 180 agent trials not yet approved; G7 waits on G6. G3.14: the first 24-hour run died at 21.5 h in a reboot (`zig-out/soak-interrupted`); a detached rerun in `zig-out/soak` began 15 Dec 11:59 IST, done about 13:00 on the 16th; pass means `report.json` has `passed: true`, then record it; it still needs an incident owner named by the user. G3.07 lacks only UW Flow. G4.07 does not exist.

**Verify.** Commit first. `docker compose -p pggql-verify up -d --wait && ./scripts/verify-clean.sh`; every `test/**/*_e2e.py`, `*_compare.py`, `query_calls.py`, `replay.py` and `tenants.py` (list in `.github/workflows/ci.yml`); `npm --prefix console test`.

**Jobs.** The soak (`rehearsal.py`); other load on this host disturbs its timing. Return to [MISSION.md](../../MISSION.md) on resume.
