# Execution handoff

**2026-12-14 · G3 · Next: G3.14**

**State.** Branch `g0/baseline`, local only. Verified: G0.01–G0.03, G0.07, G0.10, G1.01–G1.13, G2.01–G2.05, G2.07–G2.13, G3.01–G3.05, G3.08–G3.12, G3.15–G3.23, G4.04, G4.05, G4.09. Partial: G3.14, G0.04, G0.05 (no CI), G0.08 ([baseline](performance.md) on a shared host). G1 cannot close before G0, and has no rehearsed rollback.

**Blockers.** Push not authorized (CI). G0.06, and with it G0.09, needs permission to fetch Todo (learn-graphql da7eeb0) and UW Flow (fa9f11d) sources.

**Next action.** G3.14: a 24-hour run is in `zig-out/soak` (started 14 Dec 13:59); pass means `report.json` has `passed: true`, then record it. It still needs an incident owner named by the user. G3.13 needs only the SQL editor (a loopback runner writes and runs a migration with the DDL role). G3.07 lacks only UW Flow (G0.09); webhooks and logical-model permissions passed at 101c3a3. G3.06 needs permission to pull PostGIS. G2 exit and G2.06 need Todo.

**Verify.** Commit first. `docker compose -p pggql-verify up -d --wait && ./scripts/verify-clean.sh`; every `test/**/*_e2e.py`, `*_compare.py`, `query_calls.py`, `replay.py` and `tenants.py` (list in `.github/workflows/ci.yml`); `npm --prefix console test`.

**Jobs.** The soak (`rehearsal.py`); other load on this host disturbs its timing. Return to [MISSION.md](../../MISSION.md) on resume.
