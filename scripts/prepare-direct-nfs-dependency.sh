#!/bin/bash
# Build a pinned, portable libnfs userspace dependency in the repository cache.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(pwd)/.build/standard-protocol-deps"
version=8.1.0
sha=7a8c39bed7678b84ac0ab4607b64b5ce44e14c1bbe463cc072314ff4e75754ae
archive="$root/libnfs-$version.tar.gz"
source="$root/libnfs-libnfs-$version"
archs="${CD_NFS_ARCHS:-$(uname -m)}"
suffix=""
if [[ "$archs" = "arm64;x86_64" ]]; then suffix="-universal"; fi
prefix="$root/libnfs-source-$version$suffix"
mkdir -p "$root"
if [[ ! -f "$archive" ]]; then
  /usr/bin/curl -fL --connect-timeout 12 --max-time 150 -o "$archive.tmp" "https://github.com/sahlberg/libnfs/archive/refs/tags/libnfs-$version.tar.gz"
  mv "$archive.tmp" "$archive"
fi
printf '%s  %s\n' "$sha" "$archive" | shasum -a 256 -c
if [[ ! -d "$source" ]]; then tar -xzf "$archive" -C "$root"; fi
python3 Native/NFS/patch-libnfs.py "$source"
if command -v cmake >/dev/null; then
  cmake_bin="$(command -v cmake)"
else
  venv="$root/cmake-venv"
  if [[ ! -x "$venv/bin/cmake" ]]; then
    python3 -m venv "$venv"
    "$venv/bin/python" -m pip install 'cmake==4.1.3'
  fi
  cmake_bin="$venv/bin/cmake"
fi
"$cmake_bin" -S "$source" -B "$root/libnfs-build-$version$suffix" -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_OSX_DEPLOYMENT_TARGET=13.0 -DCMAKE_OSX_ARCHITECTURES="$archs" \
  -DBUILD_SHARED_LIBS=ON -DENABLE_TESTS=OFF -DENABLE_UTILS=OFF -DENABLE_EXAMPLES=OFF \
  -DENABLE_TLS=OFF -DENABLE_RDMA=OFF -DENABLE_KRB5=AUTO
"$cmake_bin" --build "$root/libnfs-build-$version$suffix" --parallel 4
"$cmake_bin" --install "$root/libnfs-build-$version$suffix"
cp "$source/COPYING" "$prefix/COPYING"
cp Native/NFS/patch-libnfs.py "$prefix/CloudDrive-patch-libnfs.py"
touch "$prefix/.CloudDrive-macos-ephemeral-source-v1"
printf '%s\n' "$prefix"
