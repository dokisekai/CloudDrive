#!/bin/bash
# One-time configuration-only import from the original v0.1.1 layout.
# Never execute the old application or mutate its containers/preferences.
set +x
set +v
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
INSTALLED_APP="/Applications/CloudDrive.app"
VERIFY="$SCRIPT_DIR/verify-app-trust.sh"
INSPECTOR="$SCRIPT_DIR/inspect-legacy-v0.1.1.sh"
TOKEN=""
MARKER_MAY_EXIST=0
CLI=""
DEVELOPMENT_LAUNCH_CHECK=0
DEVELOPMENT_PROOF=""
fail() { printf '%s\n' "$*" >&2; exit 1; }
usage() {
    cat >&2 <<'USAGE'
Usage: bash migrate-v0.1.1.sh [--fallback-snapshots] [--development-launch-check] --old-app /path/to/saved/CloudDrive.app \
       --config-plist /path/to/saved/old/preferences.plist \
       --data-root /path/to/saved/old/data [--data-root /additional/old/data]
This is NOT an in-place upgrade. Save the old app and its data separately.
Install the new pre-signed app using activate.sh, quit CloudDrive, and do not
create vaults or mount domains before import. No old executable is launched.
USAGE
    exit 2
}
[[ "$EUID" -ne 0 ]] || fail 'Run as your normal macOS user, not root/sudo.'
OLD_APP="" CONFIG=""; DATA_ROOTS=()
FALLBACK_SNAPSHOTS=0
while (( $# > 0 )); do
    if [[ "$1" == --fallback-snapshots ]]; then FALLBACK_SNAPSHOTS=1; shift; continue; fi
    if [[ "$1" == --development-launch-check ]]; then DEVELOPMENT_LAUNCH_CHECK=1; shift; continue; fi
    [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || usage
    case "$1" in
        --old-app) [[ -z "$OLD_APP" ]] || usage; OLD_APP=$2 ;;
        --config-plist) [[ -z "$CONFIG" ]] || usage; CONFIG=$2 ;;
        --data-root) DATA_ROOTS+=("$2") ;;
        *) usage ;;
    esac
    shift 2
done
[[ -n "$OLD_APP" && -n "$CONFIG" && ${#DATA_ROOTS[@]} -gt 0 ]] || usage
[[ "$OLD_APP" = /* && "$CONFIG" = /* ]] || fail 'Use absolute paths for preserved legacy inputs.'
[[ -d "$OLD_APP" && ! -L "$OLD_APP" && -f "$CONFIG" && ! -L "$CONFIG" ]] || fail 'Preserved legacy app and selected preference plist must exist and not be symlinks.'
for root in "${DATA_ROOTS[@]}"; do
    [[ "$root" = /* && -d "$root" && ! -L "$root" ]] || fail 'Each preserved data root must be an existing absolute non-symlink directory.'
done
[[ -d "$INSTALLED_APP" && ! -L "$INSTALLED_APP" ]] || fail 'Install the new signed app via activate.sh first; never overwrite an old app with this importer.'
[[ ! "$OLD_APP" -ef "$INSTALLED_APP" ]] || fail 'The saved legacy app must be separate from the installed new app.'
[[ -f "$VERIFY" && -f "$SCRIPT_DIR/verify-release-identity.sh" && -f "$INSPECTOR" ]] || fail 'Extract the complete migration package; required verifier/inspector missing.'
CLI="$INSTALLED_APP/Contents/MacOS/CloudDrive"
[[ -x "$CLI" && ! -L "$CLI" ]] || fail 'Installed application executable missing.'
INSPECT_ARGS=(--old-app "$OLD_APP" --config-plist "$CONFIG")
if ((FALLBACK_SNAPSHOTS)); then INSPECT_ARGS+=(--fallback-snapshots); fi
for root in "${DATA_ROOTS[@]}"; do INSPECT_ARGS+=(--data-root "$root"); done
fingerprint_target() {
    local component details hash inode
    for component in "$INSTALLED_APP" "$INSTALLED_APP/Contents/PlugIns/CloudDriveFileProvider.appex" "$INSTALLED_APP/Contents/PlugIns/CloudDriveQuickAction.appex"; do
        details=$(/usr/bin/codesign -dv --verbose=4 "$component" 2>&1) || return 1
        hash=$(printf '%s\n' "$details" | /usr/bin/awk -F= '/^CDHash=/{print $2}')
        inode=$(/usr/bin/stat -f '%d:%i' "$component") || return 1
        [[ "$hash" =~ ^[a-fA-F0-9]{40}$ && "$inode" =~ ^[0-9]+:[0-9]+$ ]] || return 1
        printf '%s:%s\n' "$hash" "$inode"
    done
    /usr/bin/stat -f '%d:%i' "$CLI"
}
target_trusted() {
    if bash "$VERIFY" "$INSTALLED_APP" --require-gatekeeper; then return 0; fi
    ((DEVELOPMENT_LAUNCH_CHECK==1)) && [[ -n "$DEVELOPMENT_PROOF" ]] || return 1
    # This is not a Gatekeeper bypass. A verified development bundle must
    # additionally demonstrate a fresh normal LaunchServices launch of the
    # identical mapped signed binary. The proof is in-memory, invocation-only.
    bash "$VERIFY" "$INSTALLED_APP" --prepare || return 1
    [[ "$(fingerprint_target)" == "$DEVELOPMENT_PROOF" ]] || return 1
}
verify_target() {
    target_trusted || fail 'Installed app is not trusted for execution. No legacy input imported.'
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CloudDriveUpgradeProtocolVersion' "$INSTALLED_APP/Contents/Info.plist" 2>/dev/null || true)" == 1 ]] || fail 'Installed app has no compatible upgrade maintenance protocol.'
}
normal_development_launch_check() {
    local details nonce pid attempt node dev exact found signature
    bash "$VERIFY" "$INSTALLED_APP" --prepare || fail 'Invalid or revoked development signature.'
    details=$(/usr/bin/codesign -dv --verbose=4 "$INSTALLED_APP" 2>&1) || fail 'Cannot read signing identity.'
    [[ "$(printf '%s\n' "$details" | sed -n 's/^Authority=//p' | head -1)" == 'Apple Development:'* ]] || fail 'Normal launch check is only for verified Apple Development signing.'
    signature="$(fingerprint_target)" || fail 'Cannot pin installed bundle.'
    assert_quiet
    nonce=$(/usr/bin/uuidgen)
    printf '%s\n' 'Launching a read-only probe through macOS. Approve any normal OS security dialog manually; do not lower security protections.'
    /usr/bin/open -n -a "$INSTALLED_APP" --args --legacy-launch-probe "$nonce" || fail 'Normal macOS launch refused. No legacy input imported.'
    node=$(/usr/bin/stat -f '%i' "$CLI") || fail 'Missing installed executable.'
    dev=$(printf '0x%x' "$(/usr/bin/stat -f '%d' "$CLI")") || fail 'Missing installed executable device.'
    found=0
    for ((attempt=0; attempt<45; attempt++)); do
        for pid in $(/usr/bin/pgrep -u "$UID" -x CloudDrive 2>/dev/null || true); do
            exact=$(/bin/ps -p "$pid" -o command=) || continue
            [[ "$exact" == "$CLI --legacy-launch-probe $nonce" ]] || continue
            if /usr/sbin/lsof -a -p "$pid" -d txt -FfinD 2>/dev/null | /usr/bin/awk -v path="$CLI" -v inode="$node" -v device="$dev" '/^f/{i="";d=""} /^i/{i=substr($0,2)} /^D/{d=substr($0,2)} /^n/ && substr($0,2)==path && i==inode && d==device{ok=1} END{exit !ok}'; then found=1; break; fi
        done
        ((found==0)) || break
        /bin/sleep 1
    done
    ((found==1)) || fail 'No verified normal launch observed. Do not bypass macOS protections; approve normally if offered, then retry.'
    for ((attempt=0; attempt<20; attempt++)); do
        if ! /usr/bin/pgrep -u "$UID" -x CloudDrive >/dev/null 2>&1; then break; fi
        /bin/sleep 1
    done
    assert_quiet
    [[ "$(fingerprint_target)" == "$signature" ]] || fail 'Bundle changed during normal launch.'
    DEVELOPMENT_PROOF="$signature"
    printf '%s\n' 'Verified the exact development build launched through macOS and exited without starting application data services.'
}
assert_quiet() {
    local name status
    for name in CloudDrive CloudDriveFileProvider CloudDriveQuickAction; do
        if /usr/bin/pgrep -u "$UID" -x "$name" >/dev/null 2>&1; then
            fail 'CloudDrive is running. Finish all sync/file operations, quit CloudDrive and close Finder vault windows, then retry. No process is terminated by this importer.'
        else
            status=$?; [[ "$status" == 1 ]] || fail 'Cannot reliably inspect CloudDrive processes.'
        fi
    done
}
inspect() {
    local reply count_line
    reply=$(bash "$INSPECTOR" "${INSPECT_ARGS[@]}") || fail 'Legacy inspection refused import; preserve all old data and contact the maintainer.'
    count_line=$(printf '%s\n' "$reply" | /usr/bin/grep -E '^legacy_inspection=eligible_for_metadata_import_only vaults=[1-9][0-9]*$') || fail 'Legacy inspector returned no eligible configuration count.'
    [[ "$count_line" =~ ^legacy_inspection=eligible_for_metadata_import_only\ vaults=([1-9][0-9]*)$ ]] || fail 'Ambiguous legacy inspection result.'
    INSPECT_COUNT="${BASH_REMATCH[1]}"
}
read_selected_data() {
    # Read only the explicitly selected Data-valued key. Keep encoded data in
    # shell memory, never export it, pass it as argv, print it, or write plaintext.
    /usr/bin/plutil -extract saved_vaults raw -expect data -o - "$CONFIG" 2>/dev/null
}
selected_hash() { /usr/bin/shasum -a 256 < "$CONFIG" | /usr/bin/awk '{print $1}'; }
input_json() { printf '%s' "$PAYLOAD" | /usr/bin/base64 -D 2>/dev/null; }
plan() {
    local reply
    reply=$(input_json | "$CLI" --legacy-plan-v0.1.1 2>/dev/null) || fail 'New app refused the legacy configuration plan (target must be empty and records supported).'
    [[ "$reply" =~ ^CLOUDDRIVE_LEGACY_PLAN_OK\ count=([1-9][0-9]*)$ ]] || fail 'Unexpected legacy plan result; no import performed.'
    PLAN_COUNT="${BASH_REMATCH[1]}"
}
release_marker() {
    local reply
    reply=$("$CLI" --upgrade-release "$TOKEN" "$$" 2>/dev/null) || return 1
    [[ "$reply" == CLOUDDRIVE_UPGRADE_RELEASE_OK ]] || return 1
    MARKER_MAY_EXIST=0
}
cleanup() {
    local status=$?
    trap - EXIT INT TERM HUP
    unset PAYLOAD
    if (( MARKER_MAY_EXIST )); then
        # Release only our own UUID/PID. Re-check signature before executing any
        # cleanup CLI; never manually remove a marker if app identity changed.
        if target_trusted >/dev/null 2>&1 && release_marker; then :; else
            printf '%s\n' 'Unable to confirm maintenance release. Do not delete the marker or old data; contact the maintainer for safe recovery.' >&2
            status=1
        fi
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
printf '%s\n' 'Checking saved v0.1.1 metadata and current signed installation (no old code execution).'
assert_quiet
inspect
if ((DEVELOPMENT_LAUNCH_CHECK)) && ! bash "$VERIFY" "$INSTALLED_APP" --require-gatekeeper >/dev/null 2>&1; then normal_development_launch_check; fi
verify_target
assert_quiet
CONFIG_HASH=$(selected_hash) || fail 'Cannot verify selected preference snapshot.'
[[ "$CONFIG_HASH" =~ ^[0-9a-f]{64}$ ]] || fail 'Cannot verify selected preference snapshot.'
# Explicit Data-only extraction is mandatory; arbitrary plist fields are never forwarded.
unset PAYLOAD
PAYLOAD=$(read_selected_data) || fail 'Selected plist has no supported saved_vaults Data value.'
[[ -n "$PAYLOAD" && "$PAYLOAD" =~ ^[A-Za-z0-9+/]+={0,2}$ ]] || fail 'Unsupported saved_vaults encoding.'
[[ "$(selected_hash)" == "$CONFIG_HASH" ]] || fail 'Selected preference changed during inspection.'
plan
[[ "$PLAN_COUNT" == "$INSPECT_COUNT" ]] || fail 'Inspector and import plan counts differ.'
EXPECTED_COUNT="$PLAN_COUNT"
printf 'Plan: import %s configuration record(s) as new locked vaults.\n' "$EXPECTED_COUNT"
cat <<'NOTICE'
保留原旧版 App、旧容器及所有原始数据；此次仅导入受支持的配置，不导入钥匙串、密码、OAuth 凭据、待同步队列、文件缓存或旧 Finder 域。
所有新库保持锁定且不自动挂载。导入后请在应用中重新授权或输入凭据，再核对云端数据。已有新版库、旧数据未同步或未知状态时禁止自动迁移。
Fallback snapshots: preserve every original root (including unrelated historical data). Only registered clean namespaces are checked and imported.
Keep the old app and every original data container. This imports supported configuration only, not Keychain credentials, passwords, OAuth grants, queued operations, file caches or old Finder domains.
Imported vaults stay locked and do not auto-mount. Reauthorize manually, then verify remote content. Existing new vaults, unresolved legacy data or unknown state must be handled separately.
NOTICE
printf '%s' 'Type MIGRATE to approve this one-time configuration import: ' >&2
IFS= read -r consent < /dev/tty || fail 'Interactive MIGRATE confirmation required.'
[[ "$consent" == MIGRATE ]] || fail 'Migration cancelled. No new vaults imported.'
verify_target
assert_quiet
TOKEN=$(/usr/bin/uuidgen) || fail 'Cannot create maintenance token.'
MARKER_MAY_EXIST=1
acquire=$("$CLI" --upgrade-acquire "$TOKEN" "$$" 2>/dev/null) || fail 'Cannot acquire exclusive maintenance access. No import performed.'
[[ "$acquire" == CLOUDDRIVE_UPGRADE_ACQUIRE_OK ]] || fail 'Unexpected maintenance acquisition result.'
assert_quiet
# The chosen preference file and legacy scanner must agree again while gated.
[[ "$(selected_hash)" == "$CONFIG_HASH" && "$(read_selected_data)" == "$PAYLOAD" ]] || fail 'Selected legacy configuration changed; inspect again from the beginning.'
inspect
[[ "$(selected_hash)" == "$CONFIG_HASH" && "$(read_selected_data)" == "$PAYLOAD" ]] || fail 'Selected legacy configuration changed during inspection.'
plan
[[ "$PLAN_COUNT" == "$EXPECTED_COUNT" && "$INSPECT_COUNT" == "$EXPECTED_COUNT" ]] || fail 'Legacy configuration plan changed; no import performed.'
verify_target
assert_quiet
result=$(input_json | "$CLI" --legacy-import-v0.1.1 --confirm-import "$TOKEN" "$$" 2>/dev/null) || fail 'Validated import failed or was refused. Keep every original file and do not retry against a possibly nonempty target until inspected.'
[[ "$result" == "CLOUDDRIVE_LEGACY_IMPORT_OK count=$EXPECTED_COUNT" ]] || fail 'Unconfirmed import outcome; preserve original data and consult maintainer.'
release_marker || fail 'Import reported success but maintenance release could not be confirmed.'
unset PAYLOAD
printf 'Imported %s locked configuration record(s). Old data retained. Open CloudDrive manually, reauthorize, verify server state, and only then mount.\n' "$EXPECTED_COUNT"
