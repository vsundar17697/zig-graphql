# Execution handoff

**2026-12-18 · G4 · Next: CI on PR 1, G4.06, G4.08**

**State.** G3 is fully Verified (G3.06 with PostGIS, G3.14 with a soak of the shipped build). All 67 suites and the clean checkout passed on the merged build; the suites also pass on PostgreSQL 18 and 19. UW Flow's own code generator accepts the served schema and writes v2's types. Draft PR 1 is the CI run.

**Blockers.** G0.08 needs a dedicated host. G6.08 awaits confirmation of 180 agent trials.

**Next action.** Read CI on PR 1; fix what fails on Linux (found so far: loopback stubs, arm64-only image pins, `dev`'s relative path); then G0.04/05 can be marked. G4.06 waits for the numeric decision (strings or numbers) and a run of the explore sort; G4.08 needs the fenced-writer rehearsal. G6.08 needs approval of 180 agent trials; G7 waits on G6.

**Verify.** Commit first. `docker compose -p pggql-verify up -d --wait && ./scripts/verify-clean.sh`; every `python3 test/…` line in `.github/workflows/ci.yml` (pilot sources in git-ignored `zig-out/pilots`); `npm --prefix console test`.

**Jobs.** The soak (`rehearsal.py`); other load on this host disturbs its timing. Return to [MISSION.md](../../MISSION.md) on resume.
