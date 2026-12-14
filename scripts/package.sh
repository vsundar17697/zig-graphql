#!/bin/sh
# Builds a release archive, its checksum and, given a signing key, a signature.
#   scripts/package.sh <out-dir> [ssh-signing-key]
set -eu
out=${1:?usage: package.sh <out-dir> [ssh-signing-key]}
key=${2:-}
root=$(cd "$(dirname "$0")/.." && pwd)
version=$(sed -n 's/^ *\.version = "\(.*\)",$/\1/p' "$root/build.zig.zon")
name="pg-gql-$version-$(uname -s | tr '[:upper:]' '[:lower:]')-$(uname -m)"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

(cd "$root" && zig build -Doptimize=safe -p "$stage/$name")
mkdir -p "$stage/$name/docs" "$out"
cp "$root/docs/applications.md" "$root/docs/importing.md" "$stage/$name/docs/"
tar -C "$stage" -czf "$out/$name.tar.gz" "$name"
if command -v sha256sum >/dev/null; then sum=sha256sum; else sum="shasum -a 256"; fi
(cd "$out" && $sum "$name.tar.gz" >SHA256SUMS)
rm -f "$out/SHA256SUMS.sig"
if [ -n "$key" ]; then ssh-keygen -q -Y sign -f "$key" -n pg-gql "$out/SHA256SUMS"; fi
echo "$out/$name.tar.gz"
