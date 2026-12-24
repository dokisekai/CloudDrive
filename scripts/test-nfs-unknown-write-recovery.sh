#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(mktemp -d /private/tmp/clouddrive-nfs-unknown-write.XXXXXX)"
echo "Fixture evidence directory: $root"
build="${CD_TEST_MODULE_PRODUCTS:-$PWD/.build/out/Products/Debug}"
maps="${CD_TEST_MODULE_MAPS:-$PWD/.build/out/Intermediates.noindex/GeneratedModuleMaps}"
bridge="${CD_TEST_NFS_BRIDGE:-$PWD/.build/native-nfs/libCloudDriveNFS.dylib}"
[[ -f "$bridge" ]]
swiftc -parse-as-library -I "$build" -Xcc "-fmodule-map-file=$maps/scrypt.modulemap" -Xcc "-fmodule-map-file=$maps/CloudDriveCurl.modulemap" Tests/Fixtures/NAS/NFSUnknownWriteProbe.swift "$build"/{CloudDriveStorage,CloudDriveContracts,CloudDriveSupport,CloudDrivePersistence,CloudDriveSecurity,CloudDriveCurl,CryptomatorCryptoLib,scrypt}.o -lsqlite3 -lcurl -framework IOKit -framework NetFS -framework Security -o "$root/NFSUnknownWriteProbe"
docker build -q -t clouddrive-nas-test-unfs3:3.22 -f Tests/Fixtures/NAS/unfs3.Dockerfile Tests/Fixtures/NAS >/dev/null
name="clouddrive-nfs-unknown-write-$(date +%s)-$$"
started="$(date -u +%FT%T)Z"
pid=""
cleanup(){
 rc=$?
 if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; fi
 docker inspect --format '{{json .State}}' "$name" >"$root/server-state-final.json" 2>&1 || true
 docker logs "$name" >"$root/server.log" 2>&1 || true
 docker events --since "$started" --until "$(date -u +%FT%T)Z" --filter type=container --filter "container=$name" --format '{{json .}}' >"$root/events.jsonl" 2>&1 || true
 docker stop --timeout 2 "$name" >/dev/null 2>&1 || true
 docker rm "$name" >/dev/null 2>&1 || true
 echo "unknown-write EXIT=$rc evidence=$root"
 exit "$rc"
}
trap cleanup EXIT
port="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')"
docker run --name "$name" --label clouddrive-fixture=nfs-unknown-write -d -p "127.0.0.1:$port:2049" clouddrive-nas-test-unfs3:3.22 >/dev/null
for i in $(seq 1 100);do if nc -z 127.0.0.1 "$port";then break;fi;sleep .1;done
docker exec "$name" sh -c 'mkdir -p /fixture/vault && chown 1000:1000 /fixture/vault && chmod 700 /fixture/vault'
CD_TEST_NFS_TRACE=1 "$root/NFSUnknownWriteProbe" "$port" "$bridge" "$root" >"$root/runner.log" 2>&1 &
pid=$!
wait_marker(){ for i in $(seq 1 1800); do [[ -f "$root/$1" ]] && return 0; kill -0 "$pid" 2>/dev/null || { cat "$root/runner.log"; return 1; }; sleep .1;done; echo "timeout $1"; return 1; }
wait_marker write-dispatched
docker stop --timeout 2 "$name" >"$root/stop.log"
touch "$root/server-stopped"
wait_marker write-failed
docker inspect --format '{{json .State}}' "$name" >"$root/server-state-stopped.json"
docker cp "$name:/fixture" "$root/server-fixture-before"
test -z "$(find "$root/server-fixture-before/vault" -type f -print)"
test -n "$(find "$root/server-fixture-before/.clouddrive-transactions" -path '*/upload-*/payload' -type f -print)"
test -n "$(find "$root/server-fixture-before/.clouddrive-transactions" -path '*/.clouddrive-nas-lock/owner' -type f -print)"
docker start "$name" >"$root/restart.log"
for i in $(seq 1 100);do if nc -z 127.0.0.1 "$port";then break;fi;sleep .1;done
touch "$root/server-restarted"
wait "$pid"
pid=""
docker cp "$name:/fixture" "$root/server-fixture-after"
diff -r "$root/server-fixture-before" "$root/server-fixture-after"
python3 - "$root" <<'PY'
import pathlib, hashlib,sys
root=pathlib.Path(sys.argv[1])
source=(root/'expected-source').read_bytes()
for item in sorted((root/'server-fixture-after').rglob('*')):
 if item.is_file():
  b=item.read_bytes()
  print(item.relative_to(root),len(b),hashlib.sha256(b).hexdigest())
  if '/upload-' in str(item) and item.name=='payload':
   assert 0<len(b)<len(source) and b==source[:len(b)]
print('Exact persisted staging prefix and lease unchanged after restart; no final file')
PY
grep 'NFS UNKNOWN WRITE' "$root/runner.log"
