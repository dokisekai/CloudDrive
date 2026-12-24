#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
base="$(pwd)/.build/standard-protocol-deps/libnfs-source-8.1.0"
if [[ ! -f "$base/lib/libnfs.18.1.0.dylib" ]]; then
  ./scripts/prepare-direct-nfs-dependency.sh >/dev/null
fi
root=$(mktemp -d /private/tmp/cd-libnfs-probe.XXXXXX)
name="clouddrive-libnfs-fixture-$$"
trap 'docker logs "$name" 2>&1 | tail -8 || true; docker stop --timeout 2 "$name" >/dev/null 2>&1 || true; rm -rf "$root"' EXIT
cp "$base/lib/libnfs.18.1.0.dylib" "$root/libnfs.dylib"
install_name_tool -id "$root/libnfs.dylib" "$root/libnfs.dylib"
codesign --force --sign - "$root/libnfs.dylib"
xcrun clang -I"$base/include" Tests/Fixtures/NAS/direct-nfs-probe.c "$root/libnfs.dylib" -o "$root/probe"
port=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')
docker build -q -t clouddrive-nas-test-unfs3:3.22 -f Tests/Fixtures/NAS/unfs3.Dockerfile Tests/Fixtures/NAS >/dev/null
docker run --rm --name "$name" --label clouddrive-fixture=nas-test -d -p "127.0.0.1:$port:2049" clouddrive-nas-test-unfs3:3.22 >/dev/null
for i in {1..10}; do nc -z 127.0.0.1 "$port" && break; sleep 1; done
/usr/bin/timeout 20s "$root/probe" "$port"
