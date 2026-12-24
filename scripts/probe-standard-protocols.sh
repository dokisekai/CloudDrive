#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
command -v rclone >/dev/null
root="$(mktemp -d /tmp/clouddrive-protocol-probe.XXXXXX)"
mkdir -p "$root/s3/fixture" "$root/ftp" "$root/shared"
s3pid='' ftppid=''
cleanup() {
  [ -z "$s3pid" ] || kill "$s3pid" 2>/dev/null || true
  [ -z "$ftppid" ] || kill "$ftppid" 2>/dev/null || true
  rm -rf "$root"
}
trap cleanup EXIT
ports="$(python3 - <<'PY'
import socket
socks=[socket.socket(), socket.socket()]
for s in socks: s.bind(('127.0.0.1',0))
print(*(s.getsockname()[1] for s in socks))
PY
)"
read -r CD_TEST_S3_PORT CD_TEST_FTP_PORT <<< "$ports"
export CD_TEST_S3_PORT CD_TEST_FTP_PORT
export CLOUDDRIVE_TEST_SHARED_DIRECTORY="$root/shared"
rclone serve s3 "$root/s3" --auth-key fixtureaccess,fixturesecret --addr "127.0.0.1:$CD_TEST_S3_PORT" >"$root/s3.log" 2>&1 &
s3pid=$!
rclone serve ftp "$root/ftp" --user fixture --pass fixturepass --addr "127.0.0.1:$CD_TEST_FTP_PORT" >"$root/ftp.log" 2>&1 &
ftppid=$!
for i in {1..20}; do
  if nc -z 127.0.0.1 "$CD_TEST_S3_PORT" && nc -z 127.0.0.1 "$CD_TEST_FTP_PORT"; then break; fi
  sleep 1
done
nc -z 127.0.0.1 "$CD_TEST_S3_PORT"
nc -z 127.0.0.1 "$CD_TEST_FTP_PORT"
if [ "${CD_PROTOCOLS:-all}" = s3 ]; then unset CD_TEST_FTP_PORT; fi
swift run CloudDriveTestsRunner --standard-protocol-probe
