#!/usr/bin/env bash
# Clone the committed HEAD into an empty directory with an empty Zig cache and
# run the whole local gate there. Proves nothing untracked is needed.
# Expects the fixture database from `docker compose up -d --wait`.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
git clone -q "$repo" "$work/pg-gql"
cd "$work/pg-gql"
export ZIG_LOCAL_CACHE_DIR="$work/zig-cache" ZIG_GLOBAL_CACHE_DIR="$work/zig-global"
[ -d /opt/homebrew/opt/libpq/bin ] && export PATH="/opt/homebrew/opt/libpq/bin:$PATH"
echo "revision $(git rev-parse HEAD) zig $(zig version) on $(uname -sm)"
test "$(zig version)" = "$(cat .zig-version)"
zig fmt --check build.zig src test
zig build
zig build test --summary all
zig build test -Doptimize=safe
zig build test-integration --summary all
./scripts/embedding-test.sh
./scripts/app-test.sh
python3 test/integration/snapshot_e2e.py
./scripts/tls-test.sh
(cd console && npm ci --offline --no-audit --no-fund && npm test && npm run build && npm run lint)
python3 docs/production/build_view.py
git diff --exit-code --stat
echo "CLEAN CHECKOUT PASSED"
