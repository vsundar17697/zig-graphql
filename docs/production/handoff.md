# Execution handoff

**2026-12-13 · G0 · G1 · G1.04/G1.03 · Next**

**State.** Branch `g0/baseline` (local only). G0.04 and G0.05 pass locally; both stay Partial until CI runs. Zig 0.17.1 installed via brew.

**Blocker.** Push to the public repo is not authorized (user chose local commits). Needed for G0.04/G0.05 and G0 closure. Also `gh` is logged in as a non-owner account.

**G0.06 blocked.** Upstream Todo (learn-graphql da7eeb0) and UW Flow (fa9f11d) sources are not on this machine; fetching needs user permission.

**Done.** G1.01 verified locally.

**Next action.** G1.03 transaction recovery (review P0 3: src/executor/mutation.zig rollback, src/pg_wire/pool.zig reuse). Then G1.05 redaction, G1.04 limits, G1.02 session planner. G0.06 when unblocked: recreate Todo and UW Flow pilot fixtures (role schemas, operations, final rows) from [todo](../hasura-todo-pilot.md) and [uwflow](../hasura-uwflow-pilot.md), reusing `test/replay`.

**Verify.** `docker compose -p pggql-verify up -d --wait`, then `./scripts/verify-clean.sh`; `zig build && python3 test/replay/replay.py`.

**Open risks.** Linux x86-64 unverified. GraphQL HTTP audit skipped locally (npm packages not downloaded). No jobs running.

Return to [MISSION.md](../../MISSION.md) on resume.
