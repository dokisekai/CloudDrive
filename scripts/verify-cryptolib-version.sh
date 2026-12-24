#!/bin/bash
# The old 1.1.0 stream patch is not applicable to the upstream 3.1.0 implementation.
set -euo pipefail
checkout=${1:?Usage: verify-cryptolib-version.sh CHECKOUT}
expected=70fe9a0e6de59934998a538557f8ec680a2590bb
actual=$(git -C "$checkout" rev-parse HEAD)
[[ "$actual" == "$expected" ]] || { echo "Unexpected CryptoLib revision: $actual" >&2; exit 1; }
git -C "$checkout" diff --quiet HEAD -- || { echo "CryptoLib checkout contains local changes" >&2; exit 1; }
printf 'CryptoLib 3.1.0 verified: %s\n' "$actual"
