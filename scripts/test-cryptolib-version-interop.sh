#!/bin/bash
# Only fresh synthetic bytes in a unique .build directory. Both inputs must
# be actual Xcode build outputs for CryptoLib 1.1.0 and 3.1.0 respectively.
set -euo pipefail
cd "$(dirname "$0")/.."
old=${1:?Usage: test-cryptolib-version-interop.sh OLD_DERIVED_DATA NEW_DERIVED_DATA [old_configuration] [new_configuration]}
new=${2:?Expected new DerivedData}
oc=${3:-Release}
nc=${4:-Release}
work=$(mktemp -d "$(pwd)/.build/cryptolib-version-interop.XXXXXX")
bash scripts/verify-cryptolib-version.sh "$new/SourcePackages/checkouts/cryptolib-swift"
# The previous build may contain the known 1.1.0 EOF patch; do not mutate it.
old_rev=$(git -C "$old/SourcePackages/checkouts/cryptolib-swift" rev-parse HEAD)
git -C "$old/SourcePackages/checkouts/cryptolib-swift" tag --points-at "$old_rev" | grep -Fx 1.1.0 >/dev/null
for version in old new; do
    if [[ $version == old ]]; then
        dd=$old; config=$oc
    else
        dd=$new; config=$nc
    fi
    products="$dd/Build/Products/$config"
    objects=("$products/CryptomatorCryptoLib.o" "$products/scrypt.o")
    if [[ $version == old ]]; then objects+=("$products/Base32.o"); fi
    swiftc -parse-as-library -I "$products" -Xcc "-fmodule-map-file=$dd/Build/Intermediates.noindex/GeneratedModuleMaps/scrypt.modulemap" Tests/Fixtures/CryptoLibVersionInterop.swift "${objects[@]}" -o "$work/$version"
done
"$work/old" write "$work/old-data"
"$work/new" read "$work/old-data"
"$work/new" write "$work/new-data"
"$work/old" read "$work/new-data"
echo "Cross-version ciphertext and names verified: $work"
