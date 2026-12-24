#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mode=${1:-all}
case "$mode" in all|webdav|smb|s3|ftp|ftps|nfs) ;; *) echo 'Usage: test-direct-mapping.sh {all|webdav|smb|s3|ftp|ftps|nfs}' >&2; exit 2;; esac
export CD_TEST_PLAIN_VFS_ONLY=1
export CD_TEST_DEEP=0 CD_TEST_VFS=0
exec scripts/test-storage-protocols.sh "$mode"
