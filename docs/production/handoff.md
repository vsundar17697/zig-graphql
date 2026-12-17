# Execution handoff

**2026-12-18 · G6 · Next: CI on PR 1, then PostgreSQL 18/19**

**State.** Branch `g0/baseline`, local only. Verified: G0.01–G0.03, G0.06, G0.07, G0.09, G0.10, G1.01–G1.13, G2.01–G2.13, G3.01–G3.05, G3.07–G3.13, G3.15–G3.23, G4.04, G4.05, G4.09, G5.01–G5.06 (G5 exit met), G6.01–G6.07, G6.09, G6.10. All 65 suites and the clean checkout passed at f1dc898. Still absent against v2: [standard](../standard.md), “Not provided”. Partial: G3.14, G4.06 (front ends not run; UW Flow's must convert rating strings, see [inventory](../../test/corpus/pilots/inventory.json)), G4.08 (needs certified clients), G0.04, G0.05 (no CI), G0.08 ([baseline](performance.md) on a shared host). G1 cannot close before G0, and has no rehearsed rollback. G4.07 does not exist.

**Blockers.** G0.08 needs a dedicated host. G6.08 awaits confirmation of 180 agent trials.

**Next action.** G3.14 is Verified: the 24-hour soak passed on the current build. Draft PR 1 is the CI run; the replay job failed on Linux for two reasons now fixed locally (stubs bound to loopback; image pins were arm64-only digests, now multi-arch). Push, read CI, fix what remains. Then run the suites against PostgreSQL 18 and 19 (images local), PostGIS (pulled; G3.06) and the front-end installs (approved, scripts off). G7 waits on G6.

**Verify.** Commit first. `docker compose -p pggql-verify up -d --wait && ./scripts/verify-clean.sh`; every `python3 test/…` line in `.github/workflows/ci.yml` (pilot sources in git-ignored `zig-out/pilots`); `npm --prefix console test`.

**Jobs.** The soak (`rehearsal.py`); other load on this host disturbs its timing. Return to [MISSION.md](../../MISSION.md) on resume.
