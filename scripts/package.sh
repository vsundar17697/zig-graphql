#!/bin/sh
# Builds a release archive, its checksum and, given a signing key, a signature.
#   scripts/package.sh <out-dir> [ssh-signing-key]
# It needs the C library of the machine it was built on, or a later one: build
# on the oldest system you run. The console in it needs Node.js 22 to build. PG_GQL_CPU names a newer CPU than the baseline.
set -eu
out=${1:?usage: package.sh <out-dir> [ssh-signing-key]}
key=${2:-}
cpu=${PG_GQL_CPU:-baseline}
root=$(cd "$(dirname "$0")/.." && pwd)
version=$(sed -n 's/^ *\.version = "\(.*\)",$/\1/p' "$root/build.zig.zon")
name="pg-gql-$version-$(uname -s | tr '[:upper:]' '[:lower:]')-$(uname -m)"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

(cd "$root" && zig build -Doptimize=safe -Dcpu="$cpu" -p "$stage/$name")
(cd "$root/console" && npm ci --ignore-scripts --no-audit --no-fund && npm run build) >&2
mkdir -p "$stage/$name/docs" "$stage/$name/share" "$out"
# Served where PG_GQL_CONSOLE_DIR names it.
cp -R "$root/console/dist" "$stage/$name/share/console"
cp -R "$root/docs/guides" "$root/docs/operations" "$root/docs/reference" "$stage/$name/docs/"
cp "$root/docs/importing.md" "$root/docs/standard.md" "$stage/$name/docs/"
cp "$root/LICENSE" "$root/THIRD_PARTY_NOTICES.md" "$stage/$name/"
python3 "$root/scripts/parts.py" >"$stage/$name/sbom.cdx.json"
# What was built, with what, and what it links. TLS is libpq's.
if command -v otool >/dev/null; then
    linked=$(otool -L "$stage/$name/bin/pg-gql-server" | tail -n +2 | awk '{print $1}')
else
    linked=$(ldd "$stage/$name/bin/pg-gql-server" | awk '/=>/ {print $3}')
fi
"$stage/$name/bin/pg-gql" version | python3 -c '
import json, sys
built = json.load(sys.stdin)
built.update(zig=sys.argv[1], os=sys.argv[2], arch=sys.argv[3], cpu=sys.argv[4], libraries=sys.argv[5].split(), postgres_tested=[16, 17, 18, 19])
json.dump(built, sys.stdout, indent=1, sort_keys=True)
' "$(zig version)" "$(uname -s)" "$(uname -m)" "$cpu" "$linked" >"$stage/$name/release.json"
tar -C "$stage" -czf "$out/$name.tar.gz" "$name"
if command -v sha256sum >/dev/null; then sum=sha256sum; else sum="shasum -a 256"; fi
(cd "$out" && $sum "$name.tar.gz" >SHA256SUMS)
rm -f "$out/SHA256SUMS.sig"
if [ -n "$key" ]; then ssh-keygen -q -Y sign -f "$key" -n pg-gql "$out/SHA256SUMS"; fi
echo "$out/$name.tar.gz"
