#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mode="${1:-all}"
case "$mode" in webdav|smb|s3|ftp|ftps|nfs|all) ;; *) echo 'Usage: scripts/test-nas-protocols.sh [webdav|smb|s3|ftp|ftps|nfs|all]'; exit 2 ;; esac
# Optional post-package test: use the actual signed distribution's native
# bridge binaries in the isolated sandbox test runner, never the installed app.
release_frameworks=""
if [[ -n "${CD_TEST_RELEASE_APP:-}" ]]; then
  [[ "${CD_TEST_SANDBOX:-0}" == 1 ]] || { echo "Release bridge verification requires CD_TEST_SANDBOX=1" >&2; exit 2; }
  codesign --verify --deep --strict "$CD_TEST_RELEASE_APP"
  release_frameworks="$CD_TEST_RELEASE_APP/Contents/Frameworks"
  test -d "$release_frameworks"
fi
root="$(mktemp -d /private/tmp/clouddrive-nas-fixture.XXXXXX)"
mkdir -p "$root"/{shared,s3/fixture,ftp/vault,ftps/vault,nfs-data,nfs-mount}
pids=()
smbName=""
smbPort=""
nfsName=""
nfsStartedAt=""
cleanup() {
  local result=$?
  if [[ "$result" != 0 && "${CD_TEST_PRESERVE_FAILURE_DIAGNOSTICS:-0}" = 1 ]]; then
    local diag
    diag="$(mktemp -d /private/tmp/clouddrive-nas-failure-evidence.XXXXXX)" || true
    if [[ -n "$diag" ]]; then
      echo "Fixture failure diagnostics: $diag" >&2
      if [[ -n "$nfsName" ]]; then
        docker inspect --format '{{json .State}}' "$nfsName" >"$diag/nfs-state.json" 2>&1 || true
        docker logs --tail 250 "$nfsName" >"$diag/nfs-server.log" 2>&1 || true
        docker stats --no-stream "$nfsName" >"$diag/nfs-stats.txt" 2>&1 || true
        if [[ -n "$nfsStartedAt" ]]; then
          docker events --since "$nfsStartedAt" --until "$(date -u -v+1S +%FT%TZ)" --filter type=container --filter "container=$nfsName" --format '{{json .}}' >"$diag/nfs-events.jsonl" 2>&1 || true
        fi
        if docker inspect -f '{{.State.Running}}' "$nfsName" 2>/dev/null | grep -q true; then
          docker exec "$nfsName" sh -c 'find /fixture -type f -exec stat -c "%n %s %i %Y" {} +; find /fixture -type d -print' >"$diag/nfs-physical-tree.txt" 2>&1 || true
        else
          # A crashed disposable fixture is intentionally retained until
          # diagnostics finish; preserve only its generated test data.
          mkdir -p "$diag/nfs-fixture"
          docker cp "$nfsName:/fixture/." "$diag/nfs-fixture" >"$diag/nfs-copy.txt" 2>&1 || true
          find "$diag/nfs-fixture" -type f -print >"$diag/nfs-physical-tree.txt" 2>&1 || true
        fi
      fi
      if [[ -n "$smbName" ]]; then
        docker inspect --format '{{json .State}}' "$smbName" >"$diag/smb-state.json" 2>&1 || true
        docker logs --tail 250 "$smbName" >"$diag/smb-server.log" 2>&1 || true
      fi
      find "$root" -maxdepth 2 -type f -name '*.log' -exec cp {} "$diag/" \; || true
      if [[ -n "${report:-}" && -f "$report" ]]; then cp "$report" "$diag/runner.log" || true; fi
    fi
  fi
  if [ -n "$smbName" ]; then docker stop --timeout 2 "$smbName" >/dev/null 2>&1 || true; fi
  for pid in "${pids[@]+${pids[@]}}"; do kill "$pid" 2>/dev/null || true; done
  if [ -n "$nfsName" ]; then
    docker stop --timeout 2 "$nfsName" >/dev/null 2>&1 || true
    docker rm "$nfsName" >/dev/null 2>&1 || true
  fi
  # Only synthetic fixtures; keep caller-provided report location.
  rm -rf "$root"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
export CLOUDDRIVE_TEST_SHARED_DIRECTORY="$root/shared"
unset CD_TEST_S3_PORT CD_TEST_FTP_PORT CD_TEST_FTPS_PORT CD_TEST_FTPS_CA CD_TEST_SMB_PORT CD_TEST_SMB_BRIDGE
newport() { python3 - <<'PY'
import socket
s=socket.socket();s.bind(('127.0.0.1',0));print(s.getsockname()[1])
PY
}
await_tcp() {
  local p=$1
  for i in {1..30}; do if nc -z 127.0.0.1 "$p" 2>/dev/null; then return 0; fi; sleep 1; done
  echo "Fixture port $p did not start" >&2; return 1
}
if [[ "$mode" = all || "$mode" = smb ]]; then
  command -v docker >/dev/null
  image=clouddrive-nas-test-samba:3.22
  docker image inspect "$image" >/dev/null 2>&1 || docker build -q -t "$image" -f Tests/Fixtures/NAS/samba.Dockerfile Tests/Fixtures/NAS
  smbPort="$(newport)"
  smbName="clouddrive-smb-fixture-$(date +%s)-$$"
  docker run --rm --name "$smbName" --label clouddrive-fixture=nas-test -d -p "127.0.0.1:$smbPort:445" "$image" >/dev/null
  await_tcp "$smbPort"
  export CD_TEST_SMB_PORT="$smbPort"
  if [[ -n "$release_frameworks" ]]; then
    export CD_TEST_SMB_BRIDGE="$release_frameworks/libCloudDriveSMB.dylib"
  else
    ./scripts/build-direct-smb-bridge.sh >/dev/null
    export CD_TEST_SMB_BRIDGE="$(pwd)/.build/native-smb/libCloudDriveSMB.dylib"
  fi
  docker exec "$smbName" sh -c 'mkdir -p /fixture/vault /fixture/foreign-lease/.clouddrive-nas-lock; chown fixture:fixture /fixture/vault; printf fixture-foreign >/fixture/foreign-lease/.clouddrive-nas-lock/owner; chown -R fixture:fixture /fixture/foreign-lease'

fi
if [[ "$mode" = all || "$mode" = s3 ]]; then
  command -v rclone >/dev/null
  export CD_TEST_S3_PORT="$(newport)"
  rclone serve s3 "$root/s3" --auth-key fixtureaccess,fixturesecret --addr "127.0.0.1:$CD_TEST_S3_PORT" >"$root/s3.log" 2>&1 &
  pids+=("$!")
  await_tcp "$CD_TEST_S3_PORT"
fi
if [[ "$mode" = all || "$mode" = ftp || "$mode" = ftps ]]; then
  fixturePython="$(pwd)/.build/protocol-fixture-venv/bin/python"
  if ! "$fixturePython" -c 'import pyftpdlib, OpenSSL' 2>/dev/null; then
    python3 -m venv .build/protocol-fixture-venv
    "$fixturePython" -m pip install 'pyftpdlib==2.2.0' 'pyOpenSSL==26.5.1'
  fi
fi
if [[ "$mode" = all || "$mode" = ftp ]]; then
  export CD_TEST_FTP_PORT="$(newport)"
  "$fixturePython" Tests/Fixtures/NAS/ftp.py --root "$root/ftp" --port "$CD_TEST_FTP_PORT" >"$root/ftp.log" 2>&1 &
  pids+=("$!")
  await_tcp "$CD_TEST_FTP_PORT"
fi
if [[ "$mode" = all || "$mode" = ftps ]]; then
  command -v openssl >/dev/null
  cat >"$root/ftps-cert.cnf" <<'CNF'
[req]
distinguished_name=dn
prompt=no
[dn]
CN=127.0.0.1
[ext]
subjectAltName=IP:127.0.0.1
keyUsage=digitalSignature,keyEncipherment,keyCertSign
extendedKeyUsage=serverAuth
basicConstraints=critical,CA:TRUE
CNF
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -config "$root/ftps-cert.cnf" -extensions ext -keyout "$root/ftps-key.pem" -out "$root/ftps-cert.pem" >/dev/null 2>&1
  export CD_TEST_FTPS_CA="$root/ftps-cert.pem"
  export CD_TEST_FTPS_PORT="$(newport)"
  "$fixturePython" Tests/Fixtures/NAS/ftp.py --root "$root/ftps" --cert "$root/ftps-cert.pem" --key "$root/ftps-key.pem" --port "$CD_TEST_FTPS_PORT" >"$root/ftps.log" 2>&1 &
  pids+=("$!")
  await_tcp "$CD_TEST_FTPS_PORT"
fi
export CD_TEST_NFS_NEGATIVE=1
export CD_TEST_DEEP="${CD_TEST_DEEP:-1}"
export CD_TEST_VFS="${CD_TEST_VFS:-1}"
unset CD_TEST_WEBDAV
if [[ "$mode" = webdav || "$mode" = all ]]; then export CD_TEST_WEBDAV=1; fi
unset CD_TEST_NFS_PORT CD_TEST_NFS_BRIDGE
if [[ "$mode" = nfs || "$mode" = all ]]; then
  command -v docker >/dev/null
  if [[ -n "$release_frameworks" ]]; then
    export CD_TEST_NFS_BRIDGE="$release_frameworks/libCloudDriveNFS.dylib"
  else
    export CD_TEST_NFS_BRIDGE="$(pwd)/.build/native-nfs/libCloudDriveNFS.dylib"
    ./scripts/build-direct-nfs-bridge.sh >/dev/null
  fi
  # Use the already built isolated fixture image, avoiding an unnecessary
  # registry handshake for identical fixture runs (as for SMB above).
  docker image inspect clouddrive-nas-test-unfs3:3.22 >/dev/null 2>&1 || docker build -q -t clouddrive-nas-test-unfs3:3.22 -f Tests/Fixtures/NAS/unfs3.Dockerfile Tests/Fixtures/NAS >/dev/null
  export CD_TEST_NFS_PORT="$(newport)"
  nfsName="clouddrive-nfs-fixture-$(date +%s)-$$"
  nfsStartedAt="$(date -u +%FT%TZ)"
  # Do not auto-remove a failed test server: retain exact crash logs and
  # state until this script finishes its diagnostic collection.
  docker run --name "$nfsName" --label clouddrive-fixture=nas-test -d -p "127.0.0.1:$CD_TEST_NFS_PORT:2049" clouddrive-nas-test-unfs3:3.22 >/dev/null
  await_tcp "$CD_TEST_NFS_PORT"
  docker exec "$nfsName" sh -c 'mkdir -p /fixture/vault; chown 1000:1000 /fixture/vault; chmod 700 /fixture/vault'
fi
report="${CD_NAS_REPORT:-$(pwd)/.build/nas-protocol-report.log}"
mkdir -p "$(dirname "$report")"
timeout_command="$(command -v timeout || command -v gtimeout || true)"
sandboxExecutable=""
if [[ "${CD_TEST_SANDBOX:-0}" = 1 ]]; then
  # The runner is compiled as-is, with an isolated signed bundle and no production App Group.
  if [[ -n "${CD_TEST_PREBUILT_RUNNER:-}" ]]; then
    bin="$CD_TEST_PREBUILT_RUNNER"
    [[ "$(basename "$bin")" = CloudDriveTestsRunner ]] || { echo "Expected isolated test runner" >&2; exit 2; }
  else
    swift build --product CloudDriveTestsRunner
    bin="$(swift build --show-bin-path)/CloudDriveTestsRunner"
    if [[ ! -x "$bin" && -x .build/out/Products/Debug/CloudDriveTestsRunner ]]; then bin="$(pwd)/.build/out/Products/Debug/CloudDriveTestsRunner"; fi
  fi
  test -x "$bin"
  echo "Sandbox input executable SHA256: $(shasum -a 256 "$bin" | awk '{print $1}')"
  app="$root/ProtocolSandbox.app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks" "$app/Contents/Resources"
  cp "$bin" "$app/Contents/MacOS/CloudDriveTestsRunner"
  cmp -s "$bin" "$app/Contents/MacOS/CloudDriveTestsRunner"
  cat >"$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>net.aabg.CloudDrive.StandardProtocolSandbox</string><key>CFBundleExecutable</key><string>CloudDriveTestsRunner</string><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleVersion</key><string>1</string><key>LSUIElement</key><true/></dict></plist>
PLIST
  cat >"$root/sandbox-entitlements.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.app-sandbox</key><true/><key>com.apple.security.network.client</key><true/><key>com.apple.security.network.server</key><true/><key>com.apple.security.files.user-selected.read-write</key><true/></dict></plist>
PLIST
  if [[ -n "${CD_TEST_NFS_BRIDGE:-}" ]]; then
    bridge_dir="$(dirname "$CD_TEST_NFS_BRIDGE")"
    cp "$bridge_dir/libCloudDriveNFS.dylib" "$bridge_dir/libnfs.18.dylib" "$app/Contents/Frameworks/"
    export CD_TEST_NFS_BRIDGE="$app/Contents/Frameworks/libCloudDriveNFS.dylib"
  fi
  if [[ -n "${CD_TEST_SMB_BRIDGE:-}" ]]; then
    bridge_dir="$(dirname "$CD_TEST_SMB_BRIDGE")"
    cp "$bridge_dir/libCloudDriveSMB.dylib" "$bridge_dir/libsmb2.7.dylib" "$app/Contents/Frameworks/"
    export CD_TEST_SMB_BRIDGE="$app/Contents/Frameworks/libCloudDriveSMB.dylib"
  fi
  if [[ -n "${CD_TEST_FTPS_CA:-}" ]]; then
    cp "$CD_TEST_FTPS_CA" "$app/Contents/Resources/fixture-ca.pem"
    export CD_TEST_FTPS_CA="$app/Contents/Resources/fixture-ca.pem"
  fi
  # Select a valid exact fingerprint, not a duplicate revoked common name.
  id=""
  for candidate in $(security find-identity -p codesigning -v 2>/dev/null | grep "Apple Development:" | grep -E '"[[:space:]]*$' | awk '{print $2}' || true); do
    probe="$root/signing-probe"
    : >"$probe"
    if codesign --force --sign "$candidate" "$probe" >/dev/null 2>&1 &&
       codesign --verify --strict "$probe" >/dev/null 2>&1; then id="$candidate"; break; fi
  done
  test -n "$id"
  for lib in "$app/Contents/Frameworks/"*.dylib; do if [[ -f "$lib" ]]; then codesign --force --sign "$id" "$lib"; fi; done
  codesign --force --sign "$id" --entitlements "$root/sandbox-entitlements.plist" "$app"
  codesign --verify --deep --strict "$app"
  sandboxExecutable="$app/Contents/MacOS/CloudDriveTestsRunner"
  # Runner selects its unique sandbox temporary directory. No production app-group entitlement.
  unset CLOUDDRIVE_TEST_SHARED_DIRECTORY
fi
run_tests() {
  if [[ -n "$sandboxExecutable" ]]; then
    if [[ -n "$timeout_command" ]]; then "$timeout_command" 15m "$sandboxExecutable" "$@"; else "$sandboxExecutable" "$@"; fi
  elif [[ -n "${CD_TEST_PREBUILT_RUNNER:-}" ]]; then
    test -x "$CD_TEST_PREBUILT_RUNNER"
    [[ "$(basename "$CD_TEST_PREBUILT_RUNNER")" = CloudDriveTestsRunner ]] || { echo "Expected isolated test runner" >&2; return 2; }
    if [[ -n "$timeout_command" ]]; then "$timeout_command" 15m "$CD_TEST_PREBUILT_RUNNER" "$@"; else "$CD_TEST_PREBUILT_RUNNER" "$@"; fi
  elif [[ -n "$timeout_command" ]]; then
    "$timeout_command" 15m swift run CloudDriveTestsRunner "$@"
  else
    swift run CloudDriveTestsRunner "$@"
  fi
}
status=0
: > "$report"
run_tests --standard-protocol-probe 2>&1 | tee -a "$report" || status=1
if [[ "${CD_TEST_DOWNLOAD_ONLY:-0}" = 1 || "${CD_TEST_STRESS_ONLY:-0}" = 1 ]]; then exit "$status"; fi
if [[ -n "$smbName" ]]; then
  if docker exec "$smbName" sh -c 'test "$(cat /fixture/foreign-lease/.clouddrive-nas-lock/owner)" = fixture-foreign && test ! -e /fixture/foreign-lease/never-write'; then
    echo "PROTOCOL PASS SMB foreign lock physically preserved" | tee -a "$report"
  else echo "PROTOCOL FAIL SMB foreign lock modified" | tee -a "$report"; status=1; fi
fi
# Observe physical server paths (not filtered protocol listings): no proprietary
# lock, stage or probe namespace may ever remain in the configured data root.
for pair in "FTP:ftp" "FTPS:ftps"; do
  label="${pair%%:*}"; folder="${pair#*:}"
  if [[ "$mode" = all || "$mode" = "$folder" ]]; then
    if [[ -d "$root/$folder/.clouddrive-transactions" ]] && [[ -z "$(find "$root/$folder/vault" -name '.clouddrive-*' -print -quit)" ]]; then
      echo "PROTOCOL PASS $label physical vault root clean; transaction area is sibling" | tee -a "$report"
    else echo "PROTOCOL FAIL $label transaction isolation" | tee -a "$report"; status=1; fi
  fi
done
if [[ -n "$smbName" ]]; then
  if docker exec "$smbName" sh -c 'test -d /fixture/.clouddrive-transactions && test -z "$(find /fixture/vault -name .clouddrive-\* -print -quit)"'; then
    echo "PROTOCOL PASS SMB physical vault root clean; transaction area is sibling" | tee -a "$report"
  else echo "PROTOCOL FAIL SMB transaction isolation" | tee -a "$report"; status=1; fi
fi
if [[ -n "$nfsName" ]]; then
  if docker exec "$nfsName" sh -c 'test -d /fixture/.clouddrive-transactions && test -z "$(find /fixture/vault -name .clouddrive-\* -print -quit)"'; then
    echo "PROTOCOL PASS NFS physical vault root clean; transaction area is sibling" | tee -a "$report"
  else echo "PROTOCOL FAIL NFS transaction isolation" | tee -a "$report"; status=1; fi
fi
if [[ ( "$mode" = webdav || "$mode" = all ) && "${CD_TEST_DEEP_ONLY:-0}" != 1 ]]; then
  run_tests --webdav-live-only 2>&1 | tee -a "$report" || status=1
fi
exit "$status"
