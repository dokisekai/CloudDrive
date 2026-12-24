#!/bin/bash
# Test exact FTP/FTPS REST reads at the native transport boundary against real
# disposable loopback servers. No production accounts or files.
set -euo pipefail
cd "$(dirname "$0")/.."
fixturePython="$(pwd)/.build/protocol-fixture-venv/bin/python"
if ! "$fixturePython" -c 'import pyftpdlib, OpenSSL' 2>/dev/null; then
  echo "Prepare fixture environment as described by scripts/test-storage-protocols.sh." >&2
  exit 2
fi
root="$(mktemp -d /private/tmp/clouddrive-ftp-range-build.XXXXXX)"
trap 'rm -rf "$root"' EXIT
xcrun clang -dynamiclib -ISources/CloudDriveCurl/include Sources/CloudDriveCurl/CloudDriveCurl.c -lcurl -o "$root/range.dylib"
"$fixturePython" Tests/Fixtures/NAS/ftp_range.py --library "$root/range.dylib"
