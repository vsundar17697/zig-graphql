#!/usr/bin/env bash
# Build the stock server and the example application from the public packages,
# test the app's rules, then run it against a disposable database.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
root="$PWD"
[ -d /opt/homebrew/opt/libpq/bin ] && export PATH="/opt/homebrew/opt/libpq/bin:$PATH"

zig build
(cd examples/reservations && zig build test && zig build)

# A downstream package cannot reach past the public modules.
private="$(mktemp -d)"
trap 'rm -rf "$private" examples/reservations/src/private_probe.zig' EXIT
printf 'test { _ = @import("../../../src/engine/root.zig"); }\n' > examples/reservations/src/private_probe.zig
if (cd examples/reservations && zig test src/private_probe.zig) >"$private/log" 2>&1; then
  echo "a private engine file was importable" >&2
  exit 1
fi
grep -q "outside module" "$private/log" || { cat "$private/log" >&2; exit 1; }

python3 test/app/reservations_test.py \
  "$root/examples/reservations/zig-out/bin/reservations" "$root/zig-out/bin/pg-gql-server"
