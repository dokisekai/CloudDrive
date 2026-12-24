#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(pwd)/.build/standard-protocol-deps"
version=7.0.0
sha=494c238c7b067781d5ceaa89bb588add88d3e6ad3733fb1f65d296ac23fc5590
archive="$root/libsmb2-$version.tar.gz"
source="$root/libsmb2-libsmb2-$version"
patched="$root/libsmb2-patched-$version"
archs="${CD_SMB_ARCHS:-$(uname -m)}"
suffix=""
if [[ "$archs" = "arm64;x86_64" ]]; then suffix="-universal"; fi
prefix="$root/libsmb2-source-$version$suffix"
mkdir -p "$root"
if [[ ! -f "$archive" ]]; then
  curl -fL --connect-timeout 12 --max-time 150 -o "$archive.tmp" "https://github.com/sahlberg/libsmb2/archive/refs/tags/libsmb2-$version.tar.gz"
  mv "$archive.tmp" "$archive"
fi
printf '%s  %s\n' "$sha" "$archive" | shasum -a 256 -c
if [[ ! -d "$source" ]]; then tar -xzf "$archive" -C "$root"; fi
patch_id=$(shasum -a 256 Native/SMB/patch-libsmb2.py | awk '{print $1}')
if [[ ! -f "$patched/.clouddrive-patch-$patch_id" ]]; then
  rm -rf "$patched"
  cp -R "$source" "$patched"
  python3 Native/SMB/patch-libsmb2.py "$patched"
  touch "$patched/.clouddrive-patch-$patch_id"
fi
if command -v cmake >/dev/null; then cmake_bin="$(command -v cmake)"
else
  venv="$root/cmake-venv"
  if [[ ! -x "$venv/bin/cmake" ]]; then
    python3 -m venv "$venv"
    "$venv/bin/python" -m pip install 'cmake==4.1.3'
  fi
  cmake_bin="$venv/bin/cmake"
fi
"$cmake_bin" -S "$patched" -B "$root/libsmb2-build-$version$suffix" -DCMAKE_BUILD_TYPE=Release \
 -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_OSX_DEPLOYMENT_TARGET=13.0 -DCMAKE_OSX_ARCHITECTURES="$archs" \
 -DBUILD_SHARED_LIBS=ON -DENABLE_UTILS=OFF -DENABLE_EXAMPLES=OFF -DENABLE_LIBKRB5=OFF -DENABLE_GSSAPI=OFF -DENABLE_OPENSSL=OFF
"$cmake_bin" --build "$root/libsmb2-build-$version$suffix" --parallel 4
"$cmake_bin" --install "$root/libsmb2-build-$version$suffix"
cp "$source/COPYING" "$prefix/COPYING"
printf '%s\n' "$prefix"
