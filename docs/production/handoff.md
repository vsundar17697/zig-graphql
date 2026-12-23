# Execution handoff

**2026-12-23 · What to do next is in [next stages](next.md).** Below is the state of the gates when they were last worked.

**2026-12-18 · G4 · Next: G4.06, G4.08**

**State.** G3 is fully Verified (G3.06 with PostGIS, G3.14 with a soak of the shipped build). All 67 suites and the clean checkout passed on the merged build; the suites also pass on PostgreSQL 18 and 19. UW Flow's own code generator accepts the served schema and writes v2's types. CI on draft PR 1 is green on x86-64 (G0.04, G0.05 Verified).

**Blockers.** G0.08 needs a dedicated host. G6.08 fails one target after two runs (below): a decision on the token claim is needed.

**Next action.** G6.08: run 2 (`evidence/agent-trials-run2.jsonl`): completion native 95.6%, control 94.4%, no elevated access, but median tokens 2.4× the control (target: half). Run 1 was 3.2×. The claim is unsupported; no threshold changed, no further spend without approval. G4.06/G4.08: numeric answers settled as strings (client change tested); Todo's browser run needs an Auth0 tenant from you, and its subscriptions are out of scope. G7 waits on G6.

**Verify.** Commit first. `docker compose -p pggql-verify up -d --wait && ./scripts/verify-clean.sh`; every `python3 test/…` line in `.github/workflows/ci.yml` (pilot sources in git-ignored `zig-out/pilots`); `npm --prefix console test`.

**Jobs.** The soak (`rehearsal.py`); other load on this host disturbs its timing. Return to [MISSION.md](../../MISSION.md) on resume.
