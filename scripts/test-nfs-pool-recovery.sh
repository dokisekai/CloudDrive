#!/usr/bin/env bash
# Pauses/resumes ONLY a fresh disposable loopback fixture. Never a named user service.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(mktemp -d /private/tmp/clouddrive-nfs-pool-recovery.XXXXXX)"
name="clouddrive-nfs-pool-recovery-$(date +%s)-$$"
started="$(date -u +%FT%T)Z"
runner_pid=""
cleanup() {
  rc=$?
  if [[ -n "$runner_pid" ]]; then kill "$runner_pid" 2>/dev/null || true; fi
  docker unpause "$name" >/dev/null 2>&1 || true
  docker inspect --format '{{json .State}}' "$name" >"$root/server-state.json" 2>&1 || true
  docker logs "$name" >"$root/server.log" 2>&1 || true
  docker stats --no-stream "$name" >"$root/server-stats.txt" 2>&1 || true
  docker events --since "$started" --until "$(date -u +%FT%T)Z" --filter type=container --filter "container=$name" --format '{{json .}}' >"$root/server-events.jsonl" 2>&1 || true
  docker stop --timeout 2 "$name" >/dev/null 2>&1 || true
  docker rm "$name" >/dev/null 2>&1 || true
  echo "NFS pool recovery evidence: $root"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
build="${CD_TEST_MODULE_PRODUCTS:-$PWD/.build/out/Products/Debug}"
maps="${CD_TEST_MODULE_MAPS:-$PWD/.build/out/Intermediates.noindex/GeneratedModuleMaps}"
bridge="${CD_TEST_NFS_BRIDGE:-$PWD/.build/native-nfs/libCloudDriveNFS.dylib}"
[[ -f "$bridge" ]]
swiftc -parse-as-library -I "$build" -Xcc "-fmodule-map-file=$maps/scrypt.modulemap" -Xcc "-fmodule-map-file=$maps/CloudDriveCurl.modulemap" \
 Tests/Fixtures/NAS/NFSPoolRecoveryProbe.swift \
 "$build"/{CloudDriveStorage,CloudDriveContracts,CloudDriveSupport,CloudDrivePersistence,CloudDriveSecurity,CloudDriveCurl,CryptomatorCryptoLib,scrypt}.o \
 -lsqlite3 -lcurl -framework IOKit -framework NetFS -framework Security -o "$root/NFSPoolRecoveryProbe"
docker build -q -t clouddrive-nas-test-unfs3:3.22 -f Tests/Fixtures/NAS/unfs3.Dockerfile Tests/Fixtures/NAS >/dev/null
port="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')"
docker run --name "$name" --label clouddrive-fixture=nfs-pool-recovery -d -p "127.0.0.1:$port:2049" clouddrive-nas-test-unfs3:3.22 >/dev/null
for i in $(seq 1 100); do if nc -z 127.0.0.1 "$port"; then break; fi; sleep .1; done
docker exec "$name" sh -c 'mkdir -p /fixture/vault; chown 1000:1000 /fixture/vault; chmod 700 /fixture/vault'
CD_TEST_NFS_TRACE=1 "$root/NFSPoolRecoveryProbe" "$port" "$bridge" "$root" >"$root/runner.log" 2>&1 &
runner_pid=$!
wait_marker() {
  for i in $(seq 1 1200); do
    if [[ -f "$root/$1" ]]; then return 0; fi
    kill -0 "$runner_pid" 2>/dev/null || { cat "$root/runner.log"; return 1; }
    sleep .1
  done
  echo "Timed out waiting for $1" >&2; return 1
}
wait_marker cold_ready
docker pause "$name" >/dev/null
touch "$root/cold_paused"
wait_marker cold_cancelled
docker unpause "$name" >/dev/null
touch "$root/cold_resumed"
wait_marker ready
docker exec "$name" sh -c 'ls -1 /proc/1/fd; cat /proc/net/tcp' >"$root/active-sockets.txt"
docker pause "$name" >/dev/null
touch "$root/paused"
wait_marker failed
docker unpause "$name" >/dev/null
touch "$root/resumed"
wait "$runner_pid"
runner_pid=""
cat "$root/runner.log" | grep 'NFS POOL PASS'
test "$(grep -c 'NFS POOL PASS' "$root/runner.log")" = 5
python3 - "$root/runner.log" <<'PYTRACE'
import errno, pathlib, re, sys
text=pathlib.Path(sys.argv[1]).read_text()
active=maximum=0; cancelled=False
for event, rc in re.findall(r'NFS_POOL_CONNECT_(BEGIN|END)(?: rc=(-?\d+))?',text):
    if event=="BEGIN":
        active+=1;maximum=max(maximum,active)
    else:
        active-=1
        if int(rc)==-errno.ECANCELED:cancelled=True
    assert 0<=active<=1,(event,active)
assert maximum==1 and active==0 and cancelled,(maximum,active,cancelled)
print("NFS POOL ASSERT maximum one cold creator; cancellation released reservation")
PYTRACE
