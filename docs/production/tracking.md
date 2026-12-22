# Update the project view

Open [view.html](../../view.html) locally. No server or network needed. Keep the view folder beside the docs.

Follow the [mission](../../MISSION.md). Refresh the [handoff](handoff.md) at each checkpoint. Keep evidence in the journal or linked test reports so a fresh session can verify it.

1. Edit [phases.md](phases.md) or the [foundation](foundation.md), [standard](standards.md), [API](api.md), [tenant](tenancy.md) and [horizon](horizon.md) guides. Keep one three-column table per guide section. Preserve IDs. Update snapshot date, phase status and feature rows.
2. Add dated evidence, decisions or principles to [journal.md](journal.md). Newest first. Include a source link and feature ID.
3. From pg-gql run `python3 docs/production/build_view.py`. Refresh the browser. Commit the Markdown and generated data.js together.

| Feature status | Meaning |
|---|---|
| Active | Work underway |
| Partial | Some proof exists |
| Next | Queued |
| P0 | Open release blocker |
| Planned | Future work |
| Verified | Acceptance passed with recorded evidence |

Horizon proposals are unscheduled and separate from phase counts. Retired IDs G4.01–03 and G4.07 stay reserved.

Phase status is Current, Planned, Blocked or Closed. Keep at most one Current phase. Close only after all checks, exit proof, dependencies and rollback review.

[Reference inventory](reference.tsv) comes from the pinned Hasura tree. Refresh using [parity instructions](parity.md). Candidate counts never indicate passing tests.
