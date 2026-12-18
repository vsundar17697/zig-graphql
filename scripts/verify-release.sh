#!/bin/sh
# Checks a release directory against the signers you trust. The signers file
# names each as: release ssh-ed25519 AAAA...
#   scripts/verify-release.sh <dir> <allowed-signers>
set -eu
dir=${1:?usage: verify-release.sh <dir> <allowed-signers>}
signers=$(cd "$(dirname "${2:?}")" && pwd)/$(basename "$2")
cd "$dir"
ssh-keygen -q -Y verify -f "$signers" -I release -n pg-gql -s SHA256SUMS.sig <SHA256SUMS
if command -v sha256sum >/dev/null; then sha256sum -c SHA256SUMS; else shasum -a 256 -c SHA256SUMS; fi
