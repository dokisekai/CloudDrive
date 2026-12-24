#!/bin/bash
# Targeted Vault Trash/management-area regression; NEVER uses a user's vault.
set -euo pipefail
cd "$(dirname "$0")/.."
no_build=0
case "${1:-}" in
  "") ;;
  --no-build) no_build=1 ;;
  *) echo "Usage: $0 [--no-build]" >&2; exit 2 ;;
esac
command -v rclone >/dev/null || { echo "rclone is required for the isolated loopback WebDAV fixture" >&2; exit 2; }
base=$(mktemp -d /private/tmp/clouddrive-concurrent-fault-trash-XXXXXX)
root="$base/vault-system-area"
shared=$(mktemp -d "$PWD/.build/CloudDriveTests-trash-webdav-XXXXXX")
mkdir "$root"
pid=
proxypid=
finish() {
    result=$?
    trap - EXIT
    if [[ -n "$proxypid" ]]; then kill "$proxypid" 2>/dev/null || true; wait "$proxypid" 2>/dev/null || true; fi
    if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
    echo "Synthetic fixture / evidence retained at: $base"
    echo "Isolated test metadata: $shared"
    exit "$result"
}
trap finish EXIT
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'; }
port=$(free_port)
proxyport=$(free_port)
while [[ "$proxyport" == "$port" ]]; do proxyport=$(free_port); done
rclone serve webdav "$root" --addr "127.0.0.1:$port" --user fixture --pass fixturepass > "$base/webdav.log" 2>&1 &
pid=$!
wait_server() {
    local p="$1"
    for _ in {1..40}; do
        if curl -fsS --max-time 1 -u fixture:fixturepass "http://127.0.0.1:$p/" >/dev/null 2>&1; then return 0; fi
        sleep 0.25
    done
    return 1
}
wait_server "$port"
python3 scripts/concurrent-fixture-fault-proxy.py serve --root "$base" --kind http --upstream "$port" --listen "$proxyport" --owner-pid "$pid" > "$base/proxy.log" 2>&1 &
proxypid=$!
wait_server "$proxyport"
export CLOUDDRIVE_TEST_SHARED_DIRECTORY="$shared"
export CD_SYSTEM_AREA_WEBDAV_ROOT="$root"
export CD_SYSTEM_AREA_WEBDAV_PORT="$proxyport"
export CD_SYSTEM_AREA_FAULT_RULE="$base/fault-control/rule.json"
export CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=1
export CLOUDDRIVE_TEST_DIRECTORY_MOVE=1
if [[ "$no_build" == 1 ]]; then
    test -x .build/debug/CloudDriveTestsRunner
    .build/debug/CloudDriveTestsRunner --suite VaultSystemArea,ContentRevision | tee "$base/regression.log"
else
    swift run CloudDriveTestsRunner --suite VaultSystemArea,ContentRevision | tee "$base/regression.log"
fi
