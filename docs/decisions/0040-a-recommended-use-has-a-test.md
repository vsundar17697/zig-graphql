# 0040: A recommended use has a test

Status: accepted and implemented, 25 December 2026.

People choose an engine by what it says it is for. Such a list is easy to write and
goes stale silently: a feature is dropped, a test is renamed, a limit changes.

## Decisions

**The list is in the README,** where people decide, and nowhere else. It says what
the engine is for, what it is not for and what to use then, and how to shape it.

**Each recommended use names the tests that hold it.** `check.py` fails CI if one
does not exist, if it is not run for each
change, or if a link or its heading is gone. A use
that nothing tests is not recommended.

**A use that people judge by speed has a load** in the performance check, so that a
pull request cannot make it slower unseen. Looking for those without one found
five: tenants that share tables, search, similar rows, REST endpoints and cached
answers. They are in `test/perf/uses.py`.

**What it is not for is as plain,** with something else to use. "Not released" stays
the first line of it until an application has run on it for real.

**The change that alters a use alters the list,** in the same pull request.

## Limits

The check shows that a test exists and runs, not that it is enough. That, and the
other products named, are judged by a reader: again at each release.

## Tests

| What | Where |
|---|---|
| Every test named in the README exists and is run for each change; every link and heading resolves | `docs/decisions/check.py`, in `ci.yml` |
| Search, similar rows, REST, cached answers and shared tenants answer as SQL by hand does, and are no slower than before | `test/perf/uses.py`, run by `test/perf/compare.py` |
| A thousand tables start, describe themselves and answer | `test/schema/large_e2e.py` |
