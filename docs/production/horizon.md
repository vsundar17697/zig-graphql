# Workflows

**Future scope.** CRUD handles records. Workflows define which changes are legal, who can make them and what happens next. The goal is to cover common application behavior with reusable Zig modules and built-in functional tests.

## Product boundary

| Focus | Responsibility | Example |
|---|---|---|
| Current roadmap | Authorized CRUD, app-owned commands, transactions and durable effects. | Create a reservation and enforce seat capacity. |
| Horizon | Declare versioned business state machines. Generate validation, test cases and coverage reports from each definition. | Confirm or release a held seat. Prove only one outcome can win. |
| Independent systems | Streaming data, subscriptions, live queries, analytics, warehouse and OLAP queries. No delivery phase or runtime dependency. | A separate service owns a live feed or a sales dashboard. |

**When to promote.** First prove the command boundary, tenant isolation and transaction recovery. Use two different apps to identify repeatable rules. Compare implementation effort, DB calls and latency against handwritten commands. Keep workflow work outside G0–G7 counts.

## Proposed progression

| Step | Feature | Acceptance and edge cases |
|---|---|---|
| H1 · Model | App-owned Zig definitions declare states, commands, guards, transitions, effects and terminal states. Pure decisions return a new state and intended effects or a typed rejection. | Reject missing targets, unreachable states, ambiguous rules and exits from terminal states. Require explicit handling of cycles. Repeat inputs give identical decisions. |
| H2 · Test | A built-in runner enumerates cases, accepts domain fixtures and shows missing coverage in CLI, CI and console. Run pure tests locally without a server. | A deliberately removed test produces an exact missing case. A changed guard breaks an independent expectation. Replay failures from a fixed seed. |
| H3 · Persist | Expose named commands through the same REST, GraphQL and Zig boundary. Commit state, version, receipt and durable intents together. | Race two commands against one version. One wins. Recheck authorization on retry. Direct CRUD cannot skip transitions. Rollback leaves no effect. |
| H4 · Recover | Pin a definition version per instance. Resume from persisted state. Explicitly map old states before retiring a definition. | Restart after commit and before dispatch. Reconcile uncertain effects. Block incompatible upgrades. Preserve tenant and instance identity. |

No general scheduler, stream processor or distributed transaction coordinator. A command or a verified callback advances a workflow. External effects require deduplication or reconciliation.

## Example · seat reservation

| Current state | Command and guard | Result |
|---|---|---|
| Requested | Hold when capacity remains | Held. Claim one seat atomically. |
| Held | Confirm with a valid approval | Confirmed. Record one confirmation intent. |
| Held | Release with permission | Released. Restore one seat. |
| Confirmed or Released | Any new command | Reject. State, capacity and effects stay unchanged. |

Every other state and command pair is invalid. A failed guard leaves state unchanged. A duplicate of a completed request uses its receipt after authorization. It never advances the machine again.

## Functional coverage

| Measure | Proposed minimum | Proof |
|---|---|---|
| Reachable states | 4 of 4 in the example | Start at Requested. Assert the resulting state and capacity after each step. |
| Allowed transitions | 3 of 3 | Cover Hold → Confirm and Hold → Release. Assert the exact effects for each path. |
| Invalid pairs | 9 of 9 | Four states × three commands minus three legal pairs. Assert rejection with no write or intent. |
| Guards | Both outcomes for every guard | Test full capacity, missing approval and denied release as separate cases. Test wrong tenant independently. |
| Recovery | Every declared failure case | Exercise duplicate delivery, stale versions, cancellation, rollback, lost responses and restart against PostgreSQL. |

**Coverage means behavior.** Count a case only when explicit assertions pass. Report missing cases by machine version, state, command and guard. Generated scaffolding needs independent expected results from the app. State and transition coverage cannot prove every path through loops or every input value.
