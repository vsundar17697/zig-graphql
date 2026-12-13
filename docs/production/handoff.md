# Execution handoff

**2026-12-13 · G0 · G0.04 · Partial**

**Next action.** Establish a reproducible checkout. From the repository root run `git status --short`, `git rev-parse HEAD` and `zig version`. Compare `.zig-version`, `build.zig.zon` and `.github/workflows/ci.yml`. Identify local files required by the build. Preserve existing edits. Distinguish committed HEAD from the working candidate.

**Acceptance.** Prove a clean checkout builds the engine and console, links an external C consumer and passes TLS 1.2 and 1.3 checks on CI. Start with `zig build` and `zig build test` using the pinned compiler. Record failures and separate local results from CI evidence.

**Evidence.** Baseline HEAD `31d39f6` had substantial local changes. [Review](review.md) records historical results for G0.01–03. Recheck assumptions against the current tree. No implementation work or running jobs from this planning session.

**Open risks.** Required sources may be untracked. CI access and platform coverage remain unverified. Use disposable PostgreSQL fixtures only. If blocked on CI, proceed with G0.05 differential replay.

**Overwrite on checkpoint.** Keep date, phase, check ID, revision and changed paths, results and evidence links, open risks, failed approaches, running jobs and the next concrete command. Return to [MISSION.md](../../MISSION.md) on resume.
