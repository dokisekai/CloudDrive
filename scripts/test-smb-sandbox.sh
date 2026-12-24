#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/build-direct-smb-bridge.sh >/dev/null
root=$(mktemp -d /private/tmp/cd-smb-direct-sandbox.XXXXXX)
app="$root/ProtocolProbe.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks"
name=clouddrive-smb-direct-sandbox-$$
trap 'docker stop --timeout 2 "$name" >/dev/null 2>&1 || true; rm -rf "$root"' EXIT
cp .build/native-smb/{libCloudDriveSMB.dylib,libsmb2.7.dylib} "$app/Contents/Frameworks/"
cat >"$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>net.aabg.CloudDrive.ProtocolSandboxProbe</string><key>CFBundleExecutable</key><string>ProtocolProbe</string><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleVersion</key><string>1</string><key>LSUIElement</key><true/></dict></plist>
PLIST
cat >"$root/entitlements.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.app-sandbox</key><true/><key>com.apple.security.network.client</key><true/><key>com.apple.security.files.user-selected.read-write</key><true/></dict></plist>
PLIST
xcrun swiftc Tests/Fixtures/NAS/direct-smb-sandbox.swift -o "$app/Contents/MacOS/ProtocolProbe"
id=$(security find-identity -p codesigning -v | awk '/Apple Development:/ {print $2;exit}')
test -n "$id"
for dylib in "$app/Contents/Frameworks/"*.dylib; do codesign --force --sign "$id" "$dylib"; done
codesign --force --sign "$id" --entitlements "$root/entitlements.plist" "$app"
codesign --verify --deep --strict "$app"
port=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')
docker image inspect clouddrive-nas-test-samba:3.22 >/dev/null 2>&1 || docker build -q -t clouddrive-nas-test-samba:3.22 -f Tests/Fixtures/NAS/samba.Dockerfile Tests/Fixtures/NAS
docker run --rm --name "$name" --label clouddrive-fixture=nas-test -d -p "127.0.0.1:$port:445" clouddrive-nas-test-samba:3.22 >/dev/null
for i in {1..10}; do nc -z 127.0.0.1 "$port" && break; sleep 1; done
/usr/bin/timeout 90s "$app/Contents/MacOS/ProtocolProbe" "$port"
if mount | grep -F "fixture@127.0.0.1:$port/" >/dev/null; then echo "PROTOCOL FAIL SMB unexpectedly mounted a volume"; exit 1; fi
