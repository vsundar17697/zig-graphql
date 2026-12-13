#!/usr/bin/env bash
# Build the engine, then link test/c/consumer.c with the system C compiler
# against zig-out only, and run it against the seeded fixture database.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

zig build
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
"${CC:-cc}" -std=c11 -Wall -Wextra -Werror test/c/consumer.c \
  -Izig-out/include -Lzig-out/lib -lpg_gql -o "$out/consumer"
LD_LIBRARY_PATH="$PWD/zig-out/lib" DYLD_LIBRARY_PATH="$PWD/zig-out/lib" "$out/consumer"
