#!/bin/bash
# Isolated acceptance of standard storage, transport truth and VFS capability
# routing. No configured production accounts, vaults or mounted user data.
set -euo pipefail
cd "$(dirname "$0")/.."
report_dir="${CD_TRANSFER_REPORT_DIR:-$(pwd)/.build/transfer-contract-report}"
mkdir -p "$report_dir"
report_dir="$(cd "$report_dir" && pwd)"
# Full capability and independent encrypted VFS checks, including range tests.
CD_TEST_SANDBOX=1 CD_NAS_REPORT="$report_dir/full.log" scripts/test-storage-protocols.sh all
# Large nonuniform payload, observed upload/download progress, random reads.
CD_TEST_SANDBOX=1 CD_TEST_DOWNLOAD_ONLY=1 CD_NAS_REPORT="$report_dir/transfer.log" scripts/test-storage-protocols.sh all
# Shared-driver concurrent sessions and version isolation.
CD_TEST_SANDBOX=1 CD_TEST_STRESS_ONLY=1 CD_NAS_REPORT="$report_dir/concurrency.log" scripts/test-storage-protocols.sh all
if [[ -n "${CD_TEST_PREBUILT_RUNNER:-}" ]]; then
  runner="$CD_TEST_PREBUILT_RUNNER"
  [[ "$(basename "$runner")" = CloudDriveTestsRunner ]] || { echo "Expected isolated test runner" >&2; exit 2; }
else
  swift build --product CloudDriveTestsRunner
  runner="$(swift build --show-bin-path)/CloudDriveTestsRunner"
  if [[ ! -x "$runner" && -x .build/out/Products/Debug/CloudDriveTestsRunner ]]; then runner="$(pwd)/.build/out/Products/Debug/CloudDriveTestsRunner"; fi
fi
test -x "$runner"
shasum -a 256 "$runner" | tee "$report_dir/runner.sha256"
isolated="$(mktemp -d /private/tmp/clouddrive-transfer-contract.XXXXXX)"
trap 'rm -rf "$isolated"' EXIT
CLOUDDRIVE_TEST_SHARED_DIRECTORY="$isolated" "$runner" --remote-download-resume-only | tee "$report_dir/verified-assembly.log"
mkdir -p "$isolated/finder"
CLOUDDRIVE_TEST_SHARED_DIRECTORY="$isolated/finder" "$runner" --download-only | tee "$report_dir/finder-download.log"
scripts/test-http-upload-progress-loopback.sh "$runner" | tee "$report_dir/http-upload.log"
scripts/test-webdav-loopback.sh "$runner" | tee "$report_dir/webdav-range.log"
scripts/test-s3-download-loopback.sh "$runner" | tee "$report_dir/s3-range.log"
scripts/test-ftp-range-loopback.sh | tee "$report_dir/ftp-range.log"
python3 Tests/Fixtures/NAS/native_range_probe.py | tee "$report_dir/native-range.log"
echo "All six standard storage transfer contracts passed."
