# Execution handoff

**2026-12-18 · G4 · Next: G4.06, G4.08**

**State.** G3 is fully Verified (G3.06 with PostGIS, G3.14 with a soak of the shipped build). All 67 suites and the clean checkout passed on the merged build; the suites also pass on PostgreSQL 18 and 19. UW Flow's own code generator accepts the served schema and writes v2's types. CI on draft PR 1 is green on x86-64 (G0.04, G0.05 Verified).

**Blockers.** G0.08 needs a dedicated host. G6.08 needs `claude` signed in (or an API key) for the trials.

**Next action.** G4.06: UW Flow's explore table is run on pg-gql's answer (backwards on strings, right with `numeric-ratings.patch`); it still needs the numeric decision (strings or numbers) and a Todo client run (Auth0); G4.08: the fenced-writer cutover now runs on UW Flow itself (`uwflow_cutover.py`); it stays Partial until the numeric decision fixes what the migrated client is and Todo's client runs. G0.08 needs a dedicated host. G6.08: tasks, graders and runner are built (`test/agent`, `grade.py --reference` passes); the 180 `claude -p` trials need the `claude` CLI logged in (`claude auth status` says it is not) or an `ANTHROPIC_API_KEY` in the environment, and a spend cap; then `run_trials.py`, `report.py`. G7 waits on G6.

**Verify.** Commit first. `docker compose -p pggql-verify up -d --wait && ./scripts/verify-clean.sh`; every `python3 test/…` line in `.github/workflows/ci.yml` (pilot sources in git-ignored `zig-out/pilots`); `npm --prefix console test`.

**Jobs.** The soak (`rehearsal.py`); other load on this host disturbs its timing. Return to [MISSION.md](../../MISSION.md) on resume.
