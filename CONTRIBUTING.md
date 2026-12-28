# Contributing

Thank you for helping. Bug reports, documentation fixes and code are all welcome. For a
vulnerability, do not open an issue: see [SECURITY.md](SECURITY.md).

## Before you write code

- **A bug:** open an issue with the version (`pg-gql version`), the metadata and request that
  show it, and what you expected.
- **A feature:** open an issue first. Some things are [left out on
  purpose](docs/standard.md#out-of-scope), and the [roadmap](docs/production/next.md) says
  what comes next.
- **A small fix:** send the pull request.

## Set up

You need Zig 0.17.1 (see `.zig-version`), libpq, Docker, Python 3.10 or later, and Node.js 22
for the console. [Getting started](docs/getting-started.md) has the installation.

```sh
zig build              # the server, the command-line tool and the C library
zig build test         # unit tests; no database needed
docker compose up -d --wait
zig build test-integration
```

If port 15432 is taken, set `PGGQL_TEST_PORT` for both Docker and the tests.

## Find your way

| Folder | Holds |
|---|---|
| [`src`](src) | One folder for each [module](docs/modules.md); the [architecture](docs/architecture.md) says how they fit |
| [`test`](test) | Integration and end-to-end suites, by subject |
| [`console`](console) | The React console |
| [`examples`](examples) | Applications that CI runs |
| [`docs`](docs/README.md) | Documentation, [decisions](docs/decisions/README.md) and the project plan |

## Before you open a pull request

```sh
zig fmt --check build.zig src test
zig build test
zig build test -Doptimize=safe
python3 docs/decisions/check.py
```

Then run what your change touches:

| If you changed | Also run |
|---|---|
| Queries, writes or permissions | `zig build test-integration`, and the suites for it in [what is tested](docs/testing.md) |
| The parser or a decoder | `zig build test --fuzz=200K -Dfuzz` |
| The pool or transactions | `zig build sim -Dsim-seed=7` |
| The C interface or public modules | `./scripts/embedding-test.sh` |
| The console | `npm ci && npm test && npm run lint && npm run build`, in `console` |
| Files of `docs/production` | `python3 docs/production/build_view.py`, and commit `view/data.js` with them |

`./scripts/verify-clean.sh` runs most of this on a clean clone of your last commit.

## What we look for

- **A test that fails without the change.** For a permission or a tenant, also one that
  tries to get past it.
- **A decision record**, if a later reader could ask "why?". The [rules are
  here](docs/decisions/README.md).
- **Documentation in the same pull request:** the guide, the
  [settings](docs/reference/configuration.md) or [commands](docs/reference/cli.md), and the
  [changelog](CHANGELOG.md) if users will notice.
- **No slowdown.** CI compares the server with the one it changes and fails at 20%.

By contributing you agree that your work is under the [Apache License 2.0](LICENSE).
