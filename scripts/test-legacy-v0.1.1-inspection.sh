#!/bin/bash
# Synthetic only: no user App, container, File Provider or Keychain.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
if (($# > 0)); then
    [[ $# == 2 && $1 == --old-app && -d "$2" ]] || { echo "Usage: test-legacy-v0.1.1-inspection.sh [--old-app OLD_APP]" >&2; exit 2; }
    external_app="$2"
else
    external_app=""
fi
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
app="$tmp/CloudDrive.app"
ext="$app/Contents/PlugIns/CloudDriveFileProvider.appex"
for bundle in "$app" "$ext"; do
    mkdir -p "$bundle/Contents/MacOS"
    case "$bundle" in *.appex) id=net.aabg.CloudDrive.CloudDriveFileProvider; name=CloudDriveFileProvider;; *) id=net.aabg.CloudDrive; name=CloudDrive;; esac
    p="$bundle/Contents/Info.plist"
    /usr/bin/plutil -create xml1 "$p"
    /usr/bin/plutil -insert CFBundleIdentifier -string "$id" "$p"
    /usr/bin/plutil -insert CFBundleExecutable -string "$name" "$p"
    /usr/bin/plutil -insert CFBundleVersion -string 1 "$p"
    /usr/bin/plutil -insert CFBundleShortVersionString -string 1.0 "$p"
    /usr/bin/plutil -insert CFBundlePackageType -string APPL "$p"
    printf '#!/bin/bash\nexit 99\n' > "$bundle/Contents/MacOS/$name"
    chmod 755 "$bundle/Contents/MacOS/$name"
done
if [[ -n "$external_app" ]]; then app="$external_app"; fi
config="$tmp/old.plist"
make_config() {
    /usr/bin/plutil -create xml1 "$config"
    local data
    data="$(printf '%s' "$1" | /usr/bin/base64)"
    /usr/bin/plutil -insert saved_vaults -data "$data" "$config"
}
valid='[{"id":"fixture-1","name":"not-for-output","storagePath":"/not-for-output","storageType":"webdav","createdAt":0,"storageConfig":{"webdav":{"_0":{"password":"SECRET-NOT-FOR-OUTPUT"}}}}]'
make_config "$valid"
root="$tmp/backup"
mkdir "$root"
hash="$(printf fixture-1 | /usr/bin/shasum -a 256 | /usr/bin/awk '{print $1}')"
dbroot="$root/Vaults/$hash"
mkdir -p "$dbroot"
/usr/bin/sqlite3 "$dbroot/sync_queue.db" '
 CREATE TABLE sync_queue(id TEXT);
 CREATE TABLE sync_commit_journal(id TEXT);
 CREATE TABLE sync_queue_move_sources(id TEXT);
 CREATE TABLE sync_queue_dependencies(id TEXT);
 CREATE TABLE sync_queue_dependency_edges(id TEXT);'
/usr/bin/sqlite3 "$dbroot/sync_metadata.db" 'CREATE TABLE sync_metadata(sync_status TEXT); INSERT INTO sync_metadata VALUES ("cloudOnly"), ("synced");'
run() {
    bash "$SCRIPT_DIR/inspect-legacy-v0.1.1.sh" --old-app "$app" --data-root "$root" --config-plist "$config"
}
expect_fail() {
    local out
    if out="$(run 2>&1)"; then printf '%s\n' 'Fixture unexpectedly eligible'; exit 1; fi
    [[ "$out" != *SECRET-NOT-FOR-OUTPUT* && "$out" != *not-for-output* ]]
}
before="$(/usr/bin/shasum -a 256 "$dbroot/sync_queue.db" "$dbroot/sync_metadata.db" "$config")"
out="$(run 2>&1)"
[[ "$out" == *'legacy_inspection=eligible_for_metadata_import_only vaults=1'* && "$out" == *'direct_upgrade=refused'* ]]
[[ "$out" != *SECRET-NOT-FOR-OUTPUT* && "$out" != *not-for-output* ]]
after="$(/usr/bin/shasum -a 256 "$dbroot/sync_queue.db" "$dbroot/sync_metadata.db" "$config")"
[[ "$before" == "$after" ]]
/usr/bin/sqlite3 "$dbroot/sync_queue.db" "INSERT INTO sync_queue VALUES ('pending');"
expect_fail
/usr/bin/sqlite3 "$dbroot/sync_queue.db" "DELETE FROM sync_queue; INSERT INTO sync_commit_journal VALUES ('journal');"
expect_fail
/usr/bin/sqlite3 "$dbroot/sync_queue.db" 'DELETE FROM sync_commit_journal;'
/usr/bin/sqlite3 "$dbroot/sync_metadata.db" "INSERT INTO sync_metadata VALUES ('localOnly');"
expect_fail
/usr/bin/sqlite3 "$dbroot/sync_metadata.db" "DELETE FROM sync_metadata WHERE sync_status='localOnly';"
touch "$dbroot/sync_queue.db-wal"
expect_fail
rm "$dbroot/sync_queue.db-wal"
mkdir -p "$root/Cache/Files"
printf 'payload' > "$root/Cache/Files/local-only.txt"
expect_fail
rm "$root/Cache/Files/local-only.txt"
touch "$root/unrecognized.data"
expect_fail
rm "$root/unrecognized.data"
make_config '[{"id":"dup","name":"a","storagePath":"/","storageType":"webdav","createdAt":0},{"id":"dup","name":"b","storagePath":"/","storageType":"webdav","createdAt":0}]'
expect_fail
make_config "$valid"
rm "$dbroot/sync_metadata.db"
expect_fail
# Explicit fallback mode: independently verify both real-world namespace
# copies, including a committed WAL snapshot without mutating backup bytes.
sqlite3 "$dbroot/sync_metadata.db" 'CREATE TABLE sync_metadata(sync_status TEXT); INSERT INTO sync_metadata VALUES ("synced");'
other="$tmp/provider-backup"; mkdir -p "$other/Vaults"
cp -R "$dbroot" "$other/Vaults/$hash"
db2="$other/Vaults/$hash"
run_fallback() {
    bash "$SCRIPT_DIR/inspect-legacy-v0.1.1.sh" --fallback-snapshots --old-app "$app" --data-root "$root" --data-root "$other" --config-plist "$config"
}
out="$(run_fallback)"; [[ "$out" == *'fallback_registered_namespaces=2'* ]]
sqlite3 "$db2/sync_queue.db" 'INSERT INTO sync_queue VALUES ("pending");'
if run_fallback >/dev/null 2>&1; then echo 'Duplicate dirty namespace must be refused'; exit 1; fi
sqlite3 "$db2/sync_queue.db" 'DELETE FROM sync_queue;'
touch "$db2/unrecognized.data"
if run_fallback >/dev/null 2>&1; then echo 'Unknown registered payload must be refused'; exit 1; fi
rm "$db2/unrecognized.data"
# Capture WAL before SQLite closes its source connection. The copied backup
# contains committed changes independent of the source; the inspector must
# see the WAL row, not just the original DB image.
mkdir -p "$tmp/wal-source"
cp "$db2/sync_queue.db" "$tmp/wal-source/queue.db"
python3 - "$tmp/wal-source/queue.db" "$db2/sync_queue.db" <<'PYWAL'
import sqlite3,sys,shutil
src,dst=sys.argv[1:]; c=sqlite3.connect(src)
c.execute('pragma journal_mode=wal'); c.execute('pragma wal_autocheckpoint=0')
c.execute("insert into sync_queue values ('pending-in-wal')"); c.commit()
for suffix in ('','-wal','-shm'): shutil.copyfile(src+suffix,dst+suffix)
c.close()
PYWAL
before_wal="$(shasum -a 256 "$db2/sync_queue.db" "$db2/sync_queue.db-wal" "$db2/sync_queue.db-shm")"
if run_fallback >/dev/null 2>&1; then echo 'Committed WAL queue row must be refused'; exit 1; fi
after_wal="$(shasum -a 256 "$db2/sync_queue.db" "$db2/sync_queue.db-wal" "$db2/sync_queue.db-shm")"
[[ "$before_wal" == "$after_wal" ]]
rm "$db2/sync_queue.db" "$db2/sync_queue.db-wal" "$db2/sync_queue.db-shm"
cp "$dbroot/sync_queue.db" "$db2/sync_queue.db"
out="$(run_fallback)"; [[ "$out" == *'eligible_for_metadata_import_only vaults=1'* ]]
# Known cache bytes in a synced namespace must match both metadata and the
# SHA-256 content index. A corrupt or locally untracked file is refused.
mkdir -p "$db2/Cache/Files" "$db2/Cache/Blobs"
printf 'xyz' > "$db2/Cache/Files/file-fixture"
sample_hash="$(shasum -a 256 < "$db2/Cache/Files/file-fixture" | awk '{print $1}')"
mkdir -p "$db2/Cache/Blobs/${sample_hash:0:2}"
cp "$db2/Cache/Files/file-fixture" "$db2/Cache/Blobs/${sample_hash:0:2}/$sample_hash"
sqlite3 "$db2/sync_metadata.db" "DROP TABLE sync_metadata; CREATE TABLE sync_metadata(file_id TEXT,sync_status TEXT,size INTEGER,remote_etag TEXT); INSERT INTO sync_metadata VALUES('file-fixture','synced',3,'remote');"
sqlite3 "$db2/Cache/metadata.db" "CREATE TABLE cache_metadata(file_id TEXT,size INTEGER); INSERT INTO cache_metadata VALUES('file-fixture',3);"
sqlite3 "$db2/Cache/content-index.db" "CREATE TABLE content_index(file_id TEXT,hash TEXT,size INTEGER); INSERT INTO content_index VALUES('file-fixture','$sample_hash',3);"
out="$(run_fallback)"; [[ "$out" == *'eligible_for_metadata_import_only vaults=1'* ]]
printf 'bad' > "$db2/Cache/Files/file-fixture"
if run_fallback >/dev/null 2>&1; then echo 'Bad cached hash must be refused'; exit 1; fi
printf 'xyz' > "$db2/Cache/Files/file-fixture"
touch "$other/sync_queue.db-wal"
if run_fallback >/dev/null 2>&1; then echo 'Orphan global WAL must be refused'; exit 1; fi
rm "$other/sync_queue.db-wal"
out="$(run_fallback)"; [[ "$out" == *'eligible_for_metadata_import_only vaults=1'* ]]
if [[ -n "$external_app" ]]; then
    printf '%s\n' 'Legacy inspection passed with externally supplied read-only old App and synthetic data.'
else
    printf '%s\n' 'Legacy inspection synthetic cases passed (no real apps, containers, credentials or File Provider changes).'
fi
