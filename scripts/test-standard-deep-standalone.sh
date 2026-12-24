#!/usr/bin/env bash
# Lower-layer deep regression only. Not a substitute for integrated Sync/Finder tests.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(mktemp -d /private/tmp/clouddrive-standard-deep.XXXXXX)"
echo "Standalone deep proof artifacts: $root"
build="${CD_TEST_MODULE_PRODUCTS:-$PWD/.build/out/Products/Debug}"
maps="${CD_TEST_MODULE_MAPS:-$PWD/.build/out/Intermediates.noindex/GeneratedModuleMaps}"
sed '/^import CloudDriveCore$/d' Tests/CloudDriveCoreTests/Probes/StandardProtocolDeepProbe.swift >"$root/Deep.swift"
objects=( "$build"/{CloudDriveStorage,CloudDriveContracts,CloudDriveSupport,CloudDriveVaultFormat,CloudDriveCrypto,CloudDrivePersistence,CloudDriveSecurity,CloudDriveCurl,CryptomatorCryptoLib,scrypt}.o )
shasum -a 256 "${objects[@]}" "$root/Deep.swift" Tests/Fixtures/NAS/StandardDeepStandalone.swift >"$root/components.sha256"
swiftc -parse-as-library -I "$build" -Xcc "-fmodule-map-file=$maps/scrypt.modulemap" -Xcc "-fmodule-map-file=$maps/CloudDriveCurl.modulemap" \
 Tests/Fixtures/NAS/StandardDeepStandalone.swift "$root/Deep.swift" "${objects[@]}" \
 -lsqlite3 -lcurl -framework IOKit -framework NetFS -framework Security -o "$root/CloudDriveTestsRunner"
shasum -a 256 -c "$root/components.sha256"
shasum -a 256 "$root/CloudDriveTestsRunner" >>"$root/components.sha256"
expected=1
if [[ "${1:-all}" == all ]]; then expected=6; fi
CD_TEST_EXPECTED_DEEP_COUNT="$expected" CD_TEST_DEEP_ONLY=1 CD_TEST_PREBUILT_RUNNER="$root/CloudDriveTestsRunner" CD_TEST_PRESERVE_FAILURE_DIAGNOSTICS=1 \
 ./scripts/test-storage-protocols.sh "${1:-all}"
