#!/usr/bin/env bash
# Build the engine, then run programs that use it from outside: a C program
# compiled by the system compiler against zig-out, and a Zig package that
# depends on this one by path, whole and by single modules. Needs the fixture database and psql.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
root="$PWD"
[ -d /opt/homebrew/opt/libpq/bin ] && export PATH="/opt/homebrew/opt/libpq/bin:$PATH"

export PGHOST="${PGGQL_TEST_HOST:-127.0.0.1}" PGPORT="${PGGQL_TEST_PORT:-55432}"
export PGUSER=pggql PGPASSWORD=pggql PGDATABASE=pggql
sql() { psql -q -X -v ON_ERROR_STOP=1 -f "$1" >/dev/null; }

zig build
python3 test/bind.py pggql
out="$(mktemp -d)"
trap 'sql test/embed/teardown.sql || true; rm -rf "$out"' EXIT

"${CC:-cc}" -std=c11 -Wall -Wextra -Werror test/embed/consumer.c \
  -Izig-out/include -Lzig-out/lib -lpg_gql -lpthread -o "$out/consumer"
sql test/embed/setup.sql
LD_LIBRARY_PATH="$root/zig-out/lib" DYLD_LIBRARY_PATH="$root/zig-out/lib" \
  "$out/consumer" test/embed/owner.json test/embed/auditor.json

sql test/embed/setup.sql
(cd test/zig-consumer && zig build modules && zig build run -- ../embed/owner.json ../embed/auditor.json)
