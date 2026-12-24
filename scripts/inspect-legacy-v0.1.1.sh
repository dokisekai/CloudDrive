#!/bin/bash
# Read-only inspection of explicitly supplied, quiescent v0.1.1 backups.
# Never launches an app, accesses Keychain, changes SQLite, or prints record contents.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL=C
umask 077
fail() { printf 'legacy_inspection=refused reason=%s\n' "$1" >&2; exit 1; }
usage() {
    printf '%s\n' 'Usage: inspect-legacy-v0.1.1.sh [--fallback-snapshots] --old-app APP --data-root BACKUP_ROOT [--data-root BACKUP_ROOT ...] --config-plist SAVED_VAULTS_PLIST [--config-plist SAVED_VAULTS_PLIST ...]'
}
old_app=""
fallback_snapshots=0
roots=()
plists=()
while (($#)); do
    case "$1" in
        --fallback-snapshots) fallback_snapshots=1; shift;;
        --old-app) (($# >= 2)) || fail missing_argument; [[ -z "$old_app" ]] || fail duplicate_app; old_app=$2; shift 2;;
        --data-root) (($# >= 2)) || fail missing_argument; roots+=("$2"); shift 2;;
        --config-plist) (($# >= 2)) || fail missing_argument; plists+=("$2"); shift 2;;
        -h|--help) usage; exit 0;;
        *) fail unknown_argument;;
    esac
done
[[ -n "$old_app" ]] && (("${#roots[@]}" > 0 && "${#plists[@]}" > 0)) || { usage >&2; fail missing_inputs; }
# Do not support symlinks as explicitly selected evidence.
[[ -d "$old_app" && ! -L "$old_app" ]] || fail old_app_unreadable
old_app="$(cd "$old_app" 2>/dev/null && pwd -P 2>/dev/null)" || fail old_app_unreadable
extension="$old_app/Contents/PlugIns/CloudDriveFileProvider.appex"
[[ -d "$extension" && ! -L "$extension" ]] || fail extension_missing
plist_value() { /usr/bin/plutil -extract "$2" raw -expect string -o - -- "$1/Contents/Info.plist" 2>/dev/null; }
for bundle in "$old_app" "$extension"; do
    [[ "$(plist_value "$bundle" CFBundleShortVersionString)" == "1.0" ]] || fail unknown_legacy_version
    [[ "$(plist_value "$bundle" CFBundleVersion)" == "1" ]] || fail unknown_legacy_build
done
[[ "$(plist_value "$old_app" CFBundleIdentifier)" == "net.aabg.CloudDrive" ]] || fail unexpected_bundle_id
[[ "$(plist_value "$extension" CFBundleIdentifier)" == "net.aabg.CloudDrive.CloudDriveFileProvider" ]] || fail unexpected_extension_id
signed_component() {
    local details team
    if details="$(/usr/bin/codesign -dv --verbose=4 "$1" 2>&1)"; then
        team="$(printf '%s\n' "$details" | /usr/bin/awk -F= '$1=="TeamIdentifier"{ print $2 }')"
        [[ "$team" == 5M96Q46T25 ]] || { printf 'unverified'; return; }
        /usr/bin/codesign --verify --strict "$1" >/dev/null 2>&1 || { printf 'unverified'; return; }
        printf 'verified-same-team'
    elif [[ "$details" == *"code object is not signed at all"* ]]; then
        printf 'unsigned'
    else
        printf 'unverified'
    fi
}
main_signature="$(signed_component "$old_app")"
extension_signature="$(signed_component "$extension")"
printf 'main_signature=%s extension_signature=%s\n' "$main_signature" "$extension_signature"
printf 'direct_upgrade=refused native_domain_continuity=unverified\n'
[[ "$main_signature" != unverified && "$main_signature" == "$extension_signature" ]] || fail signature_mismatch_or_unverified
# An unsigned preview can supply historical configuration evidence but can never
# prove continuity of a File Provider domain. Even equal Team is not equal DR.
saved_json=""
vault_count=0
for prefs in "${plists[@]}"; do
    [[ -f "$prefs" && ! -L "$prefs" && -r "$prefs" ]] || fail invalid_config_plist
    # Read the embedded JSON Data into memory. Never pass it as process argv.
    candidate="$(/usr/bin/plutil -extract saved_vaults raw -expect data -o - -- "$prefs" 2>/dev/null | /usr/bin/base64 -D 2>/dev/null)" || fail invalid_saved_vaults
    [[ -n "$candidate" ]] || fail missing_saved_vaults
    if [[ -n "$saved_json" && "$candidate" != "$saved_json" ]]; then fail saved_vaults_sources_conflict; fi
    saved_json="$candidate"
done
wrapped="$(printf '{"vaults":%s}' "$saved_json" | /usr/bin/plutil -convert json -o - -- - 2>/dev/null)" || fail saved_vaults_invalid_json
vault_count="$(printf '%s' "$wrapped" | /usr/bin/plutil -extract vaults raw -expect array -o - -- - 2>/dev/null)" || fail saved_vaults_not_array
[[ "$vault_count" =~ ^[0-9]{1,7}$ ]] && ((vault_count > 0 && vault_count <= 10000)) || fail invalid_vault_count
field() { printf '%s' "$wrapped" | /usr/bin/plutil -extract "vaults.$1.$2" raw -expect "$3" -o - -- - 2>/dev/null; }
ids=()
vault_hashes=()
for ((i=0;i<vault_count;i++)); do
    id="$(field "$i" id string)" || fail invalid_vault_id
    [[ "$id" =~ ^[A-Za-z0-9_-]{1,128}$ ]] || fail invalid_vault_id
    for previous in "${ids[@]:-}"; do [[ "$previous" != "$id" ]] || fail duplicate_vault_id; done
    ids+=("$id")
    digest="$(printf "%s" "$id" | /usr/bin/shasum -a 256 | /usr/bin/awk '{print $1}')" || fail vault_namespace_invalid
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || fail vault_namespace_invalid
    vault_hashes+=("$digest")
    name="$(field "$i" name string)" || fail invalid_vault_name
    storage="$(field "$i" storagePath string)" || fail invalid_storage_path
    [[ -n "$name" && -n "$storage" ]] || fail incomplete_vault_metadata
    date_kind="$(printf "%s" "$wrapped" | /usr/bin/plutil -type "vaults.$i.createdAt" -- - 2>/dev/null)" || fail invalid_creation_date
    [[ "$date_kind" == integer || "$date_kind" == float ]] || fail invalid_creation_date
    storage_type="$(field "$i" storageType string)" || fail invalid_storage_type
    case "$storage_type" in webdav|s3|smb|ftp|pan123|local|baidupan) ;; *) fail unknown_storage_type;; esac
done
unset candidate saved_json wrapped name storage id storage_type ids digest
printf 'saved_vaults=%s config_sources=%s\n' "$vault_count" "${#plists[@]}"
# Explicit metadata-only fallback mode for the original legacy binary's
# documented sandbox fallback: app and extension can have independent copies.
# These inputs must be complete stopped backups. Never move/replay their data.
# Read WAL-aware private copies (never immutable=1 on a WAL-bearing database).
inspect_fallback_snapshots() (
    work="$(mktemp -d /tmp/clouddrive-legacy-inspect.XXXXXX)" || fail cannot_create_private_snapshot
    trap 'rm -rf "$work"' EXIT
    chmod 700 "$work"
    number() { [[ "$1" =~ ^[0-9]{1,15}$ ]]; }
    snapshot_db() {
        local src=$1 dir name f
        [[ -f "$src" && ! -L "$src" && -r "$src" && -s "$src" ]] || return 1
        [[ ! -e "$src-journal" && ! -L "$src-journal" ]] || return 1
        dir="$(mktemp -d "$work/db.XXXXXX")" || return 1
        name="$dir/db"
        for f in '' -wal -shm; do
            if [[ -e "$src$f" || -L "$src$f" ]]; then
                [[ -f "$src$f" && ! -L "$src$f" && -r "$src$f" ]] || return 1
                /bin/cp "$src$f" "$name$f" && /usr/bin/cmp -s "$src$f" "$name$f" || return 1
            fi
        done
        # Repeat comparison of original bytes after all components are copied.
        for f in '' -wal -shm; do
            if [[ -e "$src$f" || -e "$name$f" ]]; then /usr/bin/cmp -s "$src$f" "$name$f" || return 1; fi
        done
        [[ "$(q "$name" 'PRAGMA quick_check;')" == ok ]] || return 1
        printf '%s' "$name"
    }
    q() { /usr/bin/sqlite3 -init /dev/null -batch -bail -readonly "$1" "$2" </dev/null 2>/dev/null; }
    zero() { local n; n="$(q "$1" "$2")" && [[ "$n" == 0 ]]; }
    queue_clean() {
        local db=$1 t
        for t in sync_queue sync_commit_journal sync_queue_move_sources sync_queue_dependencies sync_queue_dependency_edges; do
            zero "$db" "SELECT COUNT(*) FROM $t;" || return 1
        done
        # A prior newer installation may have left a global queue schema in
        # the legacy extension fallback container. Check every known extra
        # execution/intent table if present; never ignore non-empty evidence.
        for t in sync_quarantined_journals sync_wal_legacy_links sync_relocation_gates sync_create_lineage sync_local_only_payloads; do
            if [[ "$(q "$db" "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='$t';")" == 1 ]]; then zero "$db" "SELECT COUNT(*) FROM $t;" || return 1; fi
        done
        zero "$db" "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT IN ('sync_queue','sync_commit_journal','sync_queue_move_sources','sync_queue_dependencies','sync_queue_dependency_edges','sync_queue_schema_versions','sync_quarantined_journals','sync_wal_legacy_links','sync_relocation_gates','sync_create_lineage','sync_local_only_payloads');"
    }
    meta_clean() {
        zero "$1" "SELECT COUNT(*) FROM sync_metadata WHERE sync_status IS NULL OR sync_status NOT IN ('synced','cloudOnly');" &&
        zero "$1" "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name != 'sync_metadata';"
    }
    scan_namespace() (
        local d=$1 qdb mdb cdb idb f rel size hash recorded idx n
        [[ -d "$d" && ! -L "$d" ]] || fail invalid_registered_namespace
        /usr/bin/find -P "$d" -print >/dev/null 2>&1 || fail incomplete_data_root_scan
        [[ -z "$(/usr/bin/find -P "$d" -type l -print -quit)" ]] || fail symlink_in_registered_namespace
        qdb="$(snapshot_db "$d/sync_queue.db")" || fail invalid_fallback_queue_snapshot
        mdb="$(snapshot_db "$d/sync_metadata.db")" || fail invalid_fallback_metadata_snapshot
        queue_clean "$qdb" && meta_clean "$mdb" || fail pending_or_dirty_fallback_namespace
        # All recognized cache data is retained, not migrated. Permit cached
        # bytes only when content index, cache metadata, synchronized record,
        # size and SHA-256 match; an unrecognized payload still fails closed.
        cdb=""; idb=""
        if [[ -e "$d/Cache/metadata.db" || -e "$d/Cache/content-index.db" ]]; then
            cdb="$(snapshot_db "$d/Cache/metadata.db")" || fail invalid_legacy_cache_snapshot
            idb="$(snapshot_db "$d/Cache/content-index.db")" || fail invalid_legacy_content_index
            zero "$idb" "ATTACH DATABASE '$mdb' AS m; ATTACH DATABASE '$cdb' AS c; SELECT COUNT(*) FROM c.cache_metadata cm LEFT JOIN content_index ci ON ci.file_id=cm.file_id LEFT JOIN m.sync_metadata sm ON sm.file_id=cm.file_id WHERE ci.file_id IS NULL OR sm.file_id IS NULL OR sm.sync_status!='synced' OR sm.remote_etag IS NULL OR sm.size!=cm.size OR ci.size!=cm.size;" || fail unproven_cached_metadata
            zero "$idb" "ATTACH DATABASE '$mdb' AS m; SELECT COUNT(*) FROM content_index ci LEFT JOIN m.sync_metadata sm ON sm.file_id=ci.file_id WHERE sm.file_id IS NULL OR sm.sync_status!='synced' OR sm.remote_etag IS NULL OR sm.size!=ci.size OR length(ci.hash)!=64;" || fail unproven_cached_content
        fi
        while IFS= read -r -d '' f; do
            rel="${f#"$d/"}"
            case "$rel" in
                sync_queue.db|sync_metadata.db|vfs.db|Cache/metadata.db|Cache/content-index.db)
                    case "$rel" in vfs.db) snapshot_db "$f" >/dev/null || fail invalid_vfs_snapshot;; esac;;
                sync_queue.db-wal|sync_queue.db-shm|sync_metadata.db-wal|sync_metadata.db-shm|vfs.db-wal|vfs.db-shm|Cache/metadata.db-wal|Cache/metadata.db-shm|Cache/content-index.db-wal|Cache/content-index.db-shm)
                    [[ -f "${f%-*}" ]] || fail orphan_sqlite_sidecar;;
                sync_queue.db.commit.lock|sync_queue.db.consumer.lock|FileProvider/state.json.lock|Cache/leases/*.lock)
                    [[ ! -s "$f" ]] || fail nonempty_operation_lock;;
                vfs.db.backup.*)
                    [[ "${rel#vfs.db.backup.}" =~ ^[0-9.]+$ ]] || fail unknown_backup_name
                    # A historical VFS index backup may be a pre-migration
                    # partial image. It is retained byte-for-byte and never read
                    # as live evidence, replayed or removed. The live vfs.db
                    # above still must pass SQLite integrity checks.
                    [[ -s "$f" ]] || fail empty_vfs_backup;;
                FileProvider/state.json)
                    [[ "$(/usr/bin/plutil -extract materialized raw -expect array -o - "$f" 2>/dev/null)" == 0 ]] || fail unknown_materialized_fileprovider_state
                    [[ "$(/usr/bin/plutil -type containers "$f" 2>/dev/null)" == dictionary ]] || fail invalid_fileprovider_state;;
                Cache/Files/*)
                    idx="${rel#Cache/Files/}"
                    [[ "$idx" =~ ^[A-Za-z0-9_.+=-]+$ && -n "$idb" ]] || fail unknown_cache_file_id
                    size="$(/usr/bin/stat -f '%z' "$f")" || fail cache_file_unreadable
                    number "$size" || fail invalid_cache_size
                    hash="$(/usr/bin/shasum -a 256 < "$f" | /usr/bin/awk '{print $1}')" || fail cache_hash_unreadable
                    [[ "$hash" =~ ^[a-f0-9]{64}$ ]] || fail invalid_cache_hash
                    n="$(q "$idb" "ATTACH DATABASE '$cdb' AS c; SELECT COUNT(*) FROM content_index ci JOIN c.cache_metadata cm ON ci.file_id=cm.file_id WHERE ci.file_id='$idx' AND ci.hash='$hash' AND ci.size=$size;")" || fail cache_index_unreadable
                    [[ "$n" == 1 ]] || fail unproven_cache_file;;
                Cache/Blobs/*)
                    hash="${f##*/}"
                    [[ "$hash" =~ ^[a-f0-9]{64}$ && "$rel" == "Cache/Blobs/${hash:0:2}/$hash" && -n "$idb" ]] || fail unknown_cache_blob
                    [[ "$(/usr/bin/shasum -a 256 < "$f" | /usr/bin/awk '{print $1}')" == "$hash" ]] || fail corrupt_cache_blob
                    size="$(/usr/bin/stat -f '%z' "$f")" || fail cache_file_unreadable
                    number "$size" || fail invalid_cache_size
                    n="$(q "$idb" "ATTACH DATABASE '$cdb' AS c; SELECT COUNT(*) FROM content_index ci JOIN c.cache_metadata cm ON ci.file_id=cm.file_id WHERE ci.hash='$hash' AND ci.size=$size;")" || fail cache_index_unreadable
                    number "$n" && ((n>0)) || fail unproven_cache_blob;;
                *) fail unknown_registered_namespace_payload;;
            esac
        done < <(/usr/bin/find -P "$d" -type f -print0)
        echo 'registered_namespace_clean=yes'
    )
    canonical=()
    for root in "${roots[@]}"; do
        [[ -d "$root" && ! -L "$root" ]] || fail invalid_data_root
        root="$(cd "$root" && pwd -P)" || fail invalid_data_root
        [[ "$root" != / && "$root" != "$HOME" ]] || fail broad_data_root
        for prior in "${canonical[@]:-}"; do
            [[ -z "$prior" || ( "$root" != "$prior" && "$root" != "$prior/"* && "$prior" != "$root/"* ) ]] || fail duplicate_or_nested_backup_roots
        done
        /usr/bin/find -P "$root" -print >/dev/null 2>&1 || fail incomplete_data_root_scan
        canonical+=("$root")
        # A historical global queue must also be clean. Never use it in lieu
        # of an exact registered vault namespace. Unclassified collateral
        # stays in the retained backup and is not presented as migrated.
        for global in sync_queue.db sync_metadata.db; do
            for suffix in -wal -shm -journal; do
                if [[ -e "$root/$global$suffix" || -L "$root/$global$suffix" ]]; then
                    [[ -f "$root/$global" && ! -L "$root/$global" ]] || fail orphan_global_sqlite_sidecar
                fi
            done
        done
        if [[ -e "$root/sync_queue.db" || -L "$root/sync_queue.db" ]]; then qdb="$(snapshot_db "$root/sync_queue.db")" || fail invalid_global_queue; queue_clean "$qdb" || fail pending_global_queue; fi
        if [[ -e "$root/sync_metadata.db" || -L "$root/sync_metadata.db" ]]; then mdb="$(snapshot_db "$root/sync_metadata.db")" || fail invalid_global_metadata; meta_clean "$mdb" || fail dirty_global_metadata; fi
    done
    total=0
    for digest in "${vault_hashes[@]}"; do
        evidence=0
        for root in "${canonical[@]}"; do
            d="$root/Vaults/$digest"
            if [[ -e "$d" || -L "$d" ]]; then scan_namespace "$d" || fail fallback_namespace_refused; evidence=$((evidence+1)); total=$((total+1)); fi
        done
        ((evidence>0)) || fail missing_registered_namespace
    done
    local preserved_other=0 entry registered
    for root in "${canonical[@]}"; do
        if [[ -d "$root/Vaults" && ! -L "$root/Vaults" ]]; then
            while IFS= read -r -d '' entry; do
                registered=0
                for digest in "${vault_hashes[@]}"; do [[ "${entry##*/}" != "$digest" ]] || registered=1; done
                if ((registered==0)); then preserved_other=$((preserved_other+1)); fi
            done < <(/usr/bin/find -P "$root/Vaults" -mindepth 1 -maxdepth 1 -print0)
        fi
    done
    printf 'fallback_registered_namespaces=%s preserved_roots=%s preserved_unregistered_namespaces=%s\n' "$total" "${#canonical[@]}" "$preserved_other"
    printf 'legacy_inspection=eligible_for_metadata_import_only vaults=%s\n' "$vault_count"
    printf 'requires_quiescent_complete_backup=yes requires_remote_readonly_verification=yes requires_credentials_and_domain_review=yes preserved_unclassified_data_not_imported=yes\n'
)
if ((fallback_snapshots)); then inspect_fallback_snapshots; exit $?; fi
# immutable=1 suppresses all locking and journal writes. It must NEVER be used
# when WAL/rollback journals exist; refuse even zero-byte sidecars. User must
# supply a stopped, stable backup, not a running database.
query() {
    local db=$1 sql=$2 uri
    [[ -f "$db" && -r "$db" && ! -L "$db" && -s "$db" ]] || return 1
    for suffix in -wal -shm -journal; do
        [[ ! -e "$db$suffix" && ! -L "$db$suffix" ]] || return 1
    done
    uri="${db//%/%25}"; uri="${uri//\?/%3F}"; uri="${uri//\#/%23}"
    /usr/bin/sqlite3 -init /dev/null -batch -bail -readonly "file:$uri?immutable=1" "$sql" </dev/null 2>/dev/null
}
number() { [[ "$1" =~ ^[0-9]{1,15}$ ]]; }
count_query() {
    local n
    n="$(query "$1" "$2")" || return 1
    number "$n" || return 1
    printf '%s' "$n"
}
scan_root() (
    local root=$1
    local queues=0 metadata=0 dirty=0 pending=0 journals=0 cache=0 uncertain=0 logs=0 n check db base
    [[ -d "$root" && ! -L "$root" ]] || fail invalid_data_root
    root="$(cd "$root" 2>/dev/null && pwd -P 2>/dev/null)" || fail invalid_data_root
    [[ "$root" != / && "$root" != "$HOME" ]] || fail broad_data_root
    # First prove the tree can be enumerated completely. Do not follow symlinks.
    /usr/bin/find -P "$root" -print >/dev/null 2>&1 || fail incomplete_data_root_scan
    while IFS= read -r -d '' db; do
        base="${db##*/}"
        if [[ -L "$db" ]]; then ((uncertain+=1)); continue; fi
        case "$base" in
            *-wal|*-shm|*-journal) ((uncertain+=1)); continue;;
            sync_queue.db|sync_metadata.db|vfs.db|metadata.db)
                check="$(query "$db" 'PRAGMA quick_check;')" || { ((uncertain+=1)); continue; }
                [[ "$check" == ok ]] || { ((uncertain+=1)); continue; }
                case "$base" in
                    sync_queue.db)
                        ((queues+=1))
                        n="$(count_query "$db" 'SELECT COUNT(*) FROM sync_queue;')" || { ((uncertain+=1)); continue; }
                        ((pending+=n))
                        n="$(count_query "$db" 'SELECT COUNT(*) FROM sync_commit_journal;')" || { ((uncertain+=1)); continue; }
                        ((journals+=n))
                        for table in sync_queue_move_sources sync_queue_dependencies sync_queue_dependency_edges; do
                            n="$(count_query "$db" "SELECT COUNT(*) FROM $table;")" || { ((uncertain+=1)); continue; }
                            ((journals+=n))
                        done;;
                    sync_metadata.db)
                        ((metadata+=1))
                        n="$(count_query "$db" "SELECT COUNT(*) FROM sync_metadata WHERE sync_status IS NULL OR sync_status NOT IN ('synced','cloudOnly');")" || { ((uncertain+=1)); continue; }
                        ((dirty+=n));;
                    metadata.db)
                        [[ "$db" == */Cache/metadata.db ]] || { ((uncertain+=1)); continue; }
                        n="$(count_query "$db" 'SELECT COUNT(*) FROM cache_metadata;')" || { ((uncertain+=1)); continue; }
                        ((cache+=n));;
                    vfs.db) : ;; # Rebuildable index; preserve the original snapshot.
                esac;;
            sync_queue.json|sync_metadata.json|sync_queue.json.bak|sync_metadata.json.bak)
                # Old JSON or migration backup is historical evidence not yet proven
                # safe by this inspector. Do not parse/store payloads or replay.
                [[ ! -s "$db" ]] || ((uncertain+=1));;
            *.db|*.sqlite|*.sqlite3) ((uncertain+=1));;
            *.log|*.log.*) ((logs+=1));;
            *)
                case "$db" in
                    */Cache/*|*/Staging/*|*/staging/*|*/Uploads/*|*/uploads/*|*/Trash/*|*/trash/*|*/pending/*|*/Pending/*) ((cache+=1));;
                    *) ((uncertain+=1));; # Unknown payload could be local-only.
                esac;;
        esac
    done < <(/usr/bin/find -P "$root" \( -type f -o -type l \) -print0 2>/dev/null)
    printf 'queue_databases=%s metadata_databases=%s queue_items=%s journal_or_dependency_items=%s dirty_items=%s cache_evidence=%s log_files=%s unknown_evidence=%s\n' "$queues" "$metadata" "$pending" "$journals" "$dirty" "$cache" "$logs" "$uncertain"
    (( queues > 0 && metadata > 0 && pending == 0 && journals == 0 && dirty == 0 && cache == 0 && uncertain == 0 ))
)
bad=0
# Old SyncStoragePaths uses Vaults/<SHA256(vaultId)> for each registered vault.
# A global or another vault's empty queue cannot stand in for a missing vault.
for digest in "${vault_hashes[@]}"; do
    evidence=0
    for root in "${roots[@]}"; do
        directory="$root/Vaults/$digest"
        if [[ -d "$directory" && ! -L "$directory" && -f "$directory/sync_queue.db" && -f "$directory/sync_metadata.db" ]]; then
            ((evidence+=1))
        fi
    done
    ((evidence == 1)) || fail missing_or_ambiguous_vault_namespace
done
for root in "${roots[@]}"; do
    if ! scan_root "$root"; then bad=1; fi
done
((bad == 0)) || fail unsynchronized_or_unknown_evidence_preserve_and_export
printf 'legacy_inspection=eligible_for_metadata_import_only vaults=%s\n' "$vault_count"
printf 'requires_quiescent_complete_backup=yes requires_remote_readonly_verification=yes requires_credentials_and_domain_review=yes\n'
