# Mission · Build the transactional application foundation

Take this repository through G0–G7. Deliver a production-ready, self-hosted Zig foundation that lets developers and agents ship common transactional applications with minimal code, configuration and tokens. Prove it with working applications, measured results and reproducible releases. Own implementation, verification, documentation and recovery through completion.

## Product commitments

- PostgreSQL first. Keep libpq behind a replaceable adapter. Use the pinned Zig toolchain, explicit ownership, bounded work, deterministic failure tests and small reusable packages. Split only where [a split earns its place](docs/modules.md#when-to-split).
- The app owns its executable, editable features, business rules and tests. Prove a custom command works in one deployment without a core patch or extra service.
- REST, GraphQL and embedded callers share one authorized planner and transaction boundary. CLI and console expose the same scoped operations. No model dependency or agent-only privileges.
- Lock isolation at setup. Verified membership selects storage. Stable client names survive tenant changes. Derive migrations from the locked model.
- One mandatory standard. Convert existing Hasura v2 projects once. Preserve business outcomes and permissions. Measure coverage against in-scope v2 and self-hosted Enterprise capabilities. No legacy runtime switches.
- Keep first-class workflows on the [horizon](docs/production/horizon.md). Subscriptions are served, as queries read again. Exclude data streaming, analytics, OLAP and scheduling. Retain operational telemetry and transactional effects.

## Start or resume

1. Work in `pg-gql/`, the Git repository containing this file. Treat sibling repositories as references. Inspect `git status --short` and relevant diffs. Preserve unrelated and untracked work.
2. Read the [way to 1.0](docs/roadmap.md): it alone says what comes next. For the state of an older gate read [handoff](docs/production/handoff.md), then only its section of [phases](docs/production/phases.md). Reconcile stale notes with files, tests and evidence. Follow phase dependencies and stable task IDs.
3. Consult the [spec index](docs/production/README.md) for relevant contracts. Use [standards](docs/production/standards.md) for invariants and [delivery](docs/production/delivery.md) for proof. The dashboard is generated. Earlier plans and historical tests provide context only.

## Execution loop

- Select the next unblocked check. Define the observable result, failure cases and test before editing. Keep changes focused. Reuse working components.
- Implement and run targeted tests. Review the diff for regressions, permission bypasses, tenant leaks, lifetime errors and failure recovery. Fix issues and rerun. Run applicable integration, CI and release checks before closure.
- Record commands, environment, revision or diff identity, outcomes and evidence paths. Include skipped checks and limitations. Mark Verified only with passing evidence. Never weaken a gate to advance.
- Update the checklist and [journal](docs/production/journal.md) per [tracking](docs/production/tracking.md). Run `python3 docs/production/build_view.py`. Verify generated changes. Keep reports short.
- Close a phase only after all checks, dependencies, exit proof and rollback rehearsal pass. Continue automatically. If blocked, record the exact dependency and advance independent work. Ask only for a necessary decision, access or authorization. Use disposable environments. External publication and live cutover require explicit authority.

## Context discipline

**Checkpoint after each verified check, before a reset and before yielding.** Overwrite the handoff with the current state, next action, evidence, blockers and ongoing jobs. Keep it under 250 words. Store durable decisions and test records separately. No secrets or raw logs.

**Start fresh after every phase.** Within a long phase, reset at a verified boundary before switching subsystems, or around 70% context use if visible. After two failed attempts with no new evidence, save a minimal reproduction and rejected approaches before a fresh diagnosis. Avoid resets during an unrecorded operation.

Use the host’s fresh-session or compaction feature when available. Resume from this file and the handoff. If unavailable, keep working from the checkpoint while context allows. If a new session is required, return the exact resume instruction. Never assume a reset occurred or start duplicate workers.

## Finish

Report completion only when all G0–G7 gates pass. Include a clean build, tested migration and rollback, app and tenant proofs, production diagnostics, performance and agent-efficiency results, release artifacts and documented exclusions. Otherwise report remaining IDs and evidence gaps. A plan, a green unit suite or a phase boundary alone cannot complete the mission.
