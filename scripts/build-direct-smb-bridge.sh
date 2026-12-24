#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
base="$(pwd)/.build/standard-protocol-deps/libsmb2-source-7.0.0"
out="$(pwd)/.build/native-smb"
arch_flags=(-arch "$(uname -m)")
if [[ "${CD_SMB_UNIVERSAL:-0}" = 1 ]]; then export CD_SMB_ARCHS="arm64;x86_64";base="$base-universal";out="$out-universal";arch_flags=(-arch arm64 -arch x86_64);fi
if [[ ! -e "$base/lib/libsmb2.dylib" ]]; then ./scripts/prepare-direct-smb-dependency.sh >/dev/null;fi
mkdir -p "$out"
cp -fL "$base/lib/libsmb2.dylib" "$out/libsmb2.7.dylib.new"
chmod u+w "$out/libsmb2.7.dylib.new"
mv -f "$out/libsmb2.7.dylib.new" "$out/libsmb2.7.dylib"
install_name_tool -id @rpath/libsmb2.7.dylib "$out/libsmb2.7.dylib"
codesign --force --sign - "$out/libsmb2.7.dylib"
xcrun clang "${arch_flags[@]}" -mmacosx-version-min=13.0 -dynamiclib -Wall -Wextra -I"$base/include" Native/SMB/CloudDriveSMB.c "$out/libsmb2.7.dylib" -Wl,-rpath,@loader_path -install_name @rpath/libCloudDriveSMB.dylib -o "$out/libCloudDriveSMB.dylib"
codesign --force --sign - "$out/libCloudDriveSMB.dylib"
cp "$base/COPYING" "$out/libsmb2-COPYING"
printf '%s\n' "$out/libCloudDriveSMB.dylib"
