#!/bin/bash
# Actual loopback WebDAV qualification using a uniquely created synthetic root.
# No installed File Provider or existing user's vault is accessed.
set -euo pipefail
cd "$(dirname "$0")/.."
runner="${CD_TEST_PREBUILT_RUNNER:-$PWD/.build/out/Products/Debug/CloudDriveTestsRunner}"
test -x "$runner" && [[ "$(basename "$runner")" == "CloudDriveTestsRunner" ]]
fixture="$(mktemp -d /private/tmp/cd-production-namespace-webdav.XXXXXX)"
mkdir "$fixture/webdav" "$fixture/shared"
port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
rclone serve webdav "$fixture/webdav" --addr "127.0.0.1:$port" --user fixture --pass fixturepass >"$fixture/server.log" 2>&1 &
server=$!
finish() {
  rc=$?
  trap - EXIT
  kill "$server" 2>/dev/null || true
  wait "$server" 2>/dev/null || true
  echo "Isolated qualification evidence: $fixture"
  exit "$rc"
}
trap finish EXIT
ready=0
for i in {1..40}; do
 if curl -fsS --max-time 1 -u fixture:fixturepass "http://127.0.0.1:$port/" >/dev/null; then ready=1; break; fi
 sleep 0.25
done
[[ "$ready" = 1 ]]
export CLOUDDRIVE_TEST_SHARED_DIRECTORY="$fixture/shared"
export CD_TEST_WEBDAV_PORT="$port" CD_TEST_VAULT_TRASH_ONLY=1
if [[ "${CD_REQUIRE_PRODUCTION_ADMISSION:-0}" = 1 ]]; then
 export CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=0 CLOUDDRIVE_TEST_DIRECTORY_MOVE=0
else
 export CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=1 CLOUDDRIVE_TEST_DIRECTORY_MOVE=1
fi
unset CD_TEST_S3_PORT CD_TEST_FTP_PORT CD_TEST_FTPS_PORT CD_TEST_SMB_PORT CD_TEST_NFS_PORT
"$runner" --standard-protocol-probe 2>&1 | tee "$fixture/qualification.log"
