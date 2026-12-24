#!/bin/bash
# Independent driver-only regression. Link existing compiled module objects so
# the main regression runner and build directory remain untouched.
set -euo pipefail
cd "$(dirname "$0")/.."
products="${CD_DEBUG_PRODUCTS:-$PWD/.build/out/Products/Debug}"
work="$(mktemp -d /private/tmp/clouddrive-webdav-move.XXXXXX)"
pid=
cleanup() {
  if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  rm -rf "$work"
}
trap cleanup EXIT
# CloudDriveStorage imports the package module maps; reuse the ones in the
# caller's build. Build CloudDriveTestsRunner before running this if absent.
for file in CloudDriveStorage.o CloudDriveContracts.o CloudDriveSupport.o CloudDriveCurl.o; do
  [[ -f "$products/$file" ]] || { echo "Missing Debug build: $products/$file" >&2; exit 2; }
done
if [[ -n "$(find Sources/CloudDriveStorage/WebDAV -name '*.swift' -newer "$products/CloudDriveStorage.o" -print -quit)" ]]; then
  echo "WebDAV sources changed after Debug storage compilation. Rebuild before testing." >&2
  exit 2
fi
mapdir="$products/../../Intermediates.noindex/GeneratedModuleMaps"
args=(-I "$products" -target "$(uname -m)-apple-macos14.0")
for map in "$mapdir"/*.modulemap; do
  [[ -f "$map" ]] && args+=(-Xcc "-fmodule-map-file=$map")
done
# Generated ObjC modulemaps also require the public SDK header roots
# used by the package build (the native WebDAV fixture imports Storage).
for headers in \
  .build/checkouts/gtm-session-fetcher/Sources/Core/Public \
  .build/checkouts/gtm-session-fetcher/Sources/Full/Public \
  .build/checkouts/google-api-objectivec-client-for-rest/Sources/Core/Public \
  .build/checkouts/google-api-objectivec-client-for-rest/Sources/GeneratedServices/Drive/Public; do
  [[ ! -d "$headers" ]] || args+=(-Xcc "-I$PWD/$headers")
done
args+=(-F "$products")
objects=("$products/CloudDriveStorage.o" "$products/CloudDriveContracts.o" "$products/CloudDriveSupport.o" "$products/CloudDriveCurl.o")
# Link only dependencies actually required by the storage object; all are
# existing build artifacts, never installed to the system.
for dep in CloudDriveSecurity CloudDrivePersistence CloudDriveCrypto CryptomatorCryptoLib scrypt SwiftyDropbox GoogleAPIClientForRESTCore GoogleAPIClientForREST_Drive GTMSessionFetcherCore GTMSessionFetcherFull; do
  [[ -f "$products/$dep.o" ]] && objects+=("$products/$dep.o")
done
# Use the exact SDK of the selected full Xcode; the command-line tools
# can point to a different SDK even when compiled module objects are current.
sdk="$(xcrun --sdk macosx --show-sdk-path)"
compiler="$(xcrun --sdk macosx --find swiftc)"
"$compiler" -sdk "$sdk" "${args[@]}" -parse-as-library Tests/Fixtures/NAS/webdav_move.swift "${objects[@]}" \
  -lcurl -lsqlite3 -framework IOKit -framework MSAL -Xlinker -rpath -Xlinker "$products" -o "$work/probe"
python3 Tests/Fixtures/NAS/webdav_move.py "$work" >"$work/server.log" 2>&1 &
pid=$!
for _ in {1..100}; do
  [[ -s "$work/port" ]] && break
  kill -0 "$pid"
  sleep .05
done
export CLOUDDRIVE_TEST_SHARED_DIRECTORY="$work/shared"
mkdir -p "$CLOUDDRIVE_TEST_SHARED_DIRECTORY"
"$work/probe" "http://127.0.0.1:$(cat "$work/port")/dav"
python3 - "$work" <<'PY'
from pathlib import Path
import json
import sys
root = Path(sys.argv[1])
events = [json.loads(line) for line in (root / "events.jsonl").read_text().splitlines()]
names = ("success201", "success204", "lost", "tag", "stale")
expected = [[name+"-source", name+"-target",
             '"stale"' if name == "stale" else '"source-v1"', "F",
             "rejected" if name == "stale" else "committed",
             412 if name == "stale" else (204 if name == "success204" else 201)]
            for name in names]
if events != expected:
    raise AssertionError(f"Unexpected wire requests: {events!r}")
for name in names:
    source = root / "physical" / (name + "-source")
    target = root / "physical" / (name + "-target")
    expected_bytes = (root / (name + ".expected")).read_bytes()
    if name == "stale":
        assert source.read_bytes() == expected_bytes and not target.exists()
    else:
        assert not source.exists() and target.read_bytes() == expected_bytes
print("MOVE FIXTURE PASS exactly one conditional MOVE per case and physical source/target bytes verified")
PY
