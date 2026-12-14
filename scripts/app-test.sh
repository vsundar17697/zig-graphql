#!/usr/bin/env bash
# Build the stock server and the example application from the public packages,
# test the app's rules, then run it against a disposable database.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
root="$PWD"
[ -d /opt/homebrew/opt/libpq/bin ] && export PATH="/opt/homebrew/opt/libpq/bin:$PATH"

zig build

# The app as a downstream checkout sees it: its own directory, and an engine
# package holding only what build.zig.zon publishes.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/engine" "$work/app"
paths="$(sed -n '/\.paths = \.{/,/}/s/^ *"\(.*\)",$/\1/p' build.zig.zon)"
for path in $paths; do mkdir -p "$work/engine/$(dirname "$path")"; cp -R "$path" "$work/engine/$path"; done
for path in build.zig build.zig.zon src project migrations dev; do cp -R "examples/reservations/$path" "$work/app/$path"; done
sed 's|\.path = "\.\./\.\."|.path = "../engine"|' examples/reservations/build.zig.zon >"$work/app/build.zig.zon"
(cd "$work/app" && zig build test && zig build)

# A downstream package cannot reach past the public modules, and a command
# cannot be declared without its handler.
refused() {
  if (cd "$work/app" && zig build "$@") >"$work/log" 2>&1; then
    echo "expected the downstream build to fail: $expected" >&2
    exit 1
  fi
  grep -q "$expected" "$work/log" || { cat "$work/log" >&2; exit 1; }
}
cp "$work/app/src/main.zig" "$work/main.zig"
expected="outside module"
printf 'comptime { _ = @import("../../engine/src/engine/root.zig"); }\n' >>"$work/app/src/main.zig"
refused
cp "$work/main.zig" "$work/app/src/main.zig"
expected="missing struct field: run"
printf 'const engine = @import("pg_gql").engine;\ncomptime { _ = engine.Command{ .name = "x", .result = &.{} }; }\n' >>"$work/app/src/main.zig"
refused
cp "$work/main.zig" "$work/app/src/main.zig"
(cd "$work/app" && zig build)

# A release whose handler returns something else, for the promotion checks.
cp "$work/app/zig-out/bin/reservations" "$work/reservations"
module="$work/app/src/features/reservations/module.zig"
sed -e 's|\.result = &\.{\.{ \.name = "reservation_id", \.type = \.Int }},|.result = \&.{ .{ .name = "reservation_id", .type = .Int }, .{ .name = "seat_id", .type = .Int } },|' \
  -e 's|try ctx\.set("reservation_id"|try ctx.set("seat_id", .{ .integer = ctx.int("seat_id") });\
    try ctx.set("reservation_id"|' "$module" >"$work/module.zig"
! cmp -s "$module" "$work/module.zig"
cp "$work/module.zig" "$module"
(cd "$work/app" && zig build)

python3 test/app/reservations_test.py \
  "$work/reservations" "$root/zig-out/bin/pg-gql-server" "$work/app/zig-out/bin/reservations"
