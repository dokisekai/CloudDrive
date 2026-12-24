#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
base="$(pwd)/.build/standard-protocol-deps/libnfs-source-8.1.0"
out="$(pwd)/.build/native-nfs"
arch_flags=(-arch "$(uname -m)")
if [[ "${CD_NFS_UNIVERSAL:-0}" = 1 ]]; then
  export CD_NFS_ARCHS="arm64;x86_64"
  base="$base-universal"
  out="$out-universal"
  arch_flags=(-arch arm64 -arch x86_64)
fi
if [[ ! -f "$base/lib/libnfs.18.1.0.dylib" || ! -f "$base/.CloudDrive-macos-ephemeral-source-v1" ]]; then
  ./scripts/prepare-direct-nfs-dependency.sh >/dev/null
fi
mkdir -p "$out"
cp -f "$base/lib/libnfs.18.1.0.dylib" "$out/libnfs.18.dylib.new"
chmod u+w "$out/libnfs.18.dylib.new"
mv -f "$out/libnfs.18.dylib.new" "$out/libnfs.18.dylib"
install_name_tool -id @rpath/libnfs.18.dylib "$out/libnfs.18.dylib"
codesign --force --sign - "$out/libnfs.18.dylib"
xcrun clang "${arch_flags[@]}" -mmacosx-version-min=13.0 -dynamiclib -Wall -Wextra -I"$base/include" Native/NFS/CloudDriveNFS.c "$out/libnfs.18.dylib" -Wl,-rpath,@loader_path -install_name @rpath/libCloudDriveNFS.dylib -o "$out/libCloudDriveNFS.dylib"
codesign --force --sign - "$out/libCloudDriveNFS.dylib"
cp "$base/COPYING" "$out/libnfs-COPYING"
printf '%s\n' "$out/libCloudDriveNFS.dylib"
