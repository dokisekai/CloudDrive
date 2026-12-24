#!/bin/bash
# Safe, pre-built, same-identity and same-schema upgrade. No local signing,
# data deletion, domain removal, or forced Finder / fileproviderd restart.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
INSTALLED_APP="/Applications/CloudDrive.app"
INSTALL_DIR="/Applications"
VERIFY="$SCRIPT_DIR/verify-app-trust.sh"
LOCK_DIR="$INSTALL_DIR/.CloudDrive-upgrade-lock"
WORK=""
TOKEN=""
MARKER_MAY_EXIST=0
MOVED_OLD=0
PLACED_NEW=0
SWAP_STARTED=0
STAGED=""
STAGED_IMAGE=""
RELEASE_STARTED=0
WAS_RUNNING=0
REFRESH_FINDER=1
MENU_CHANGED=0
CLI_APP=""
LAST_CLI_LOG=""
LAST_DOMAIN_HASH=""
BEFORE_DOMAIN_HASH=""
OLD_DEVELOPMENT_PROOF=""
NEW_DEVELOPMENT_PROOF=""
DEVELOPMENT_PROOF=""
DEVELOPMENT_MODE=0

apple_development_bundle() {
    local signing
    signing=$(/usr/bin/codesign -dv --verbose=4 "$1" 2>&1) || return 1
    [[ "$(printf '%s\n' "$signing" | sed -n 's/^Authority=//p' | head -1)" == 'Apple Development:'* ]]
}
fail() { printf '%s\n' "$*" >&2; exit 1; }
plist() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null; }
components=("" "Contents/PlugIns/CloudDriveFileProvider.appex" "Contents/PlugIns/CloudDriveQuickAction.appex")
bundle_ids=(net.aabg.CloudDrive net.aabg.CloudDrive.CloudDriveFileProvider net.aabg.CloudDrive.QuickAction)
executables=(CloudDrive CloudDriveFileProvider CloudDriveQuickAction)
component() { printf '%s%s\n' "$1" "${2:+/$2}"; }
exe_path() { printf '%s/Contents/MacOS/%s\n' "$(component "$1" "${components[$2]}")" "${executables[$2]}"; }

# Accept only numeric release versions. Compare dotted decimal components
# without treating leading zeroes as octal or overflowing shell arithmetic.
version_cmp() {
    local left=$1 right=$2 i a b
    local -a lhs rhs
    [[ "$left" =~ ^[0-9]{1,9}(\.[0-9]{1,9}){0,2}$ && "$right" =~ ^[0-9]{1,9}(\.[0-9]{1,9}){0,2}$ ]] || return 2
    IFS=. read -r -a lhs <<< "$left"
    IFS=. read -r -a rhs <<< "$right"
    for i in 0 1 2; do
        a=${lhs[$i]:-0}; b=${rhs[$i]:-0}
        if (( 10#$a > 10#$b )); then printf '1\n'; return; fi
        if (( 10#$a < 10#$b )); then printf '%s\n' -1; return; fi
    done
    printf '0\n'
}

validate_bundle_metadata() {
    local app=$1 short build min system arch i part candidate_short candidate_build
    short=$(plist "$app" CFBundleShortVersionString) || fail "Missing marketing version: $app"
    build=$(plist "$app" CFBundleVersion) || fail "Missing build number: $app"
    version_cmp "$short" "$short" >/dev/null || fail "Invalid release version: $short"
    version_cmp "$build" "$build" >/dev/null || fail "Invalid build number: $build"
    system=$(/usr/bin/sw_vers -productVersion) || fail 'Cannot determine macOS version.'
    arch=$(/usr/bin/uname -m) || fail 'Cannot determine CPU architecture.'
    if [[ "$(/usr/sbin/sysctl -n hw.optional.arm64 2>/dev/null || true)" == 1 ]]; then arch=arm64; fi
    [[ "$arch" == arm64 || "$arch" == x86_64 ]] || fail "Unsupported CPU: $arch"
    for i in 0 1 2; do
        part=$(component "$app" "${components[$i]}")
        [[ "$(plist "$part" CFBundleIdentifier)" == "${bundle_ids[$i]}" ]] || fail "Unexpected Bundle ID: $part"
        [[ "$(plist "$part" CFBundleExecutable)" == "${executables[$i]}" ]] || fail "Unexpected executable: $part"
        candidate_short=$(plist "$part" CFBundleShortVersionString) || fail "Missing component version: $part"
        candidate_build=$(plist "$part" CFBundleVersion) || fail "Missing component build: $part"
        [[ "$candidate_short" == "$short" && "$candidate_build" == "$build" ]] || fail "Application/extension version mismatch: $part"
        min=$(plist "$part" LSMinimumSystemVersion) || fail "Missing minimum macOS: $part"
        [[ "$(version_cmp "$system" "$min")" =~ ^(0|1)$ ]] || fail "macOS $system does not satisfy component minimum $min: $part"
        /usr/bin/lipo -verify_arch "$arch" "$(exe_path "$app" "$i")" >/dev/null 2>&1 || fail "Component does not support $arch: $part"
    done
}

# Default PlugInKit selection (-D intentionally NOT used here) must resolve
# exactly one matching installation path. Historical registrations at other
# locations are not themselves deleted; they could be another dev checkout.
selected_plugin() {
    local id=$1 path=$2 required_enabled=$3 listing
    listing=$(/usr/bin/pluginkit -m -v -i "$id") || return 1
    printf '%s\n' "$listing" | awk -F '\t' -v id="$id" -v path="$path" -v enabled="$required_enabled" '
        index($1,id "(") && NF>=4 {count++; if ($NF==path && (enabled!=1 || $1~/^\+/)) matched++}
        END {exit !(count==1 && matched==1)}'
}
register_bundle() {
    local app=$1 i attempt
    for attempt in 1 2; do
        /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app" || return 1
        for i in 1 2; do /usr/bin/pluginkit -a "$(component "$app" "${components[$i]}")" || return 1; done
        /usr/bin/pluginkit -e use -i "${bundle_ids[1]}" || return 1
        if selected_plugin "${bundle_ids[1]}" "$(component "$app" "${components[1]}")" 1 &&
           selected_plugin "${bundle_ids[2]}" "$(component "$app" "${components[2]}")" 0; then return 0; fi
        printf '%s\n' 'PlugInKit selection is stale; refreshing the verified app registration once.' >&2
    done
    printf '%s\n' 'PlugInKit still selects an unexpected installation; refusing to remove any File Provider domain or arbitrary registration.' >&2
    return 1
}

# Only request a Finder relaunch when provider/Quick Action menu,
# decoration, interaction, or localization declarations differ. Ordinary
# app-only updates must not interrupt Finder. If declaration extraction is
# unavailable, leave Finder alone and report a manual relaunch option.
menu_fingerprint() {
    local app=$1 part key i data rel
    for i in 1 2; do
        part=$(component "$app" "${components[$i]}")
        data=$(/usr/libexec/PlistBuddy -x -c 'Print :NSExtension' "$part/Contents/Info.plist" 2>/dev/null) || return 1
        printf '%s\n' "$data"
        for key in CFBundleDisplayName NSFileProviderUserInteractions; do
            if data=$(/usr/libexec/PlistBuddy -x -c "Print :$key" "$part/Contents/Info.plist" 2>/dev/null); then printf '%s\n' "$data"; else printf '%s:absent\n' "$key"; fi
        done
        if [[ -d "$part/Contents/Resources" ]]; then
            (cd "$part/Contents/Resources"; find . -type f \( -name InfoPlist.strings -o -name Localizable.strings \) -print | LC_ALL=C sort | while IFS= read -r rel; do /usr/bin/shasum -a 256 "$rel"; done) || return 1
        fi
    done
}
finder_pids() {
    local uid
    uid=$(/usr/bin/id -u) || return 1
    /bin/ps -axww -o uid=,pid=,comm= | awk -v uid="$uid" '$1==uid && $3=="/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder" {print $2}'
}
refresh_finder_once() {
    local old current tick
    old=$(finder_pids) || return 1
    [[ -n "$old" ]] || { echo 'Finder is not currently running; no process needs a refresh.'; return 0; }
    [[ "$old" =~ ^[0-9]+$ ]] || return 1
    # The consent prompt expressly requires no Finder file operations on any
    # disk. CloudDrive maintenance and idle state were checked separately.
    current=$(finder_pids) || return 1
    [[ "$current" == "$old" ]] || return 1
    /bin/kill -TERM "$old" || return 1
    for tick in {1..10}; do
        current=$(finder_pids) || return 1
        if [[ -n "$current" && "$current" != "$old" && "$current" =~ ^[0-9]+$ ]]; then
            echo 'Finder process refreshed; menu content still needs visual verification.'
            return 0
        fi
        /bin/sleep 1
    done
    return 1
}

# Verify the *loaded* binary rather than a matching process name or path.
# A pre-upgrade binary can retain the /Applications path after replacement.
# lsof reports the actual mapped executable inode and device; no database
# names/content are printed, and inaccessible process metadata fails closed.
loaded_identity_matches() {
    local pid=$1 expected=$2 node dev
    node=$(/usr/bin/stat -f '%i' "$expected") || return 1
    dev=$(/usr/bin/stat -f '%d' "$expected") || return 1
    dev=$(printf '0x%x' "$dev")
    /usr/sbin/lsof -a -p "$pid" -d txt -FfinD 2>/dev/null | awk -v path="$expected" -v inode="$node" -v device="$dev" '
        /^f/{i=""; d=""} /^i/{i=substr($0,2)} /^D/{d=substr($0,2)}
        /^n/ && substr($0,2)==path && i==inode && d==device {ok=1}
        END {exit !ok}'
}
processes() {
    # Other accounts may run their own separately installed app. Never stop
    # their processes; refuse replacement if they run the shared bundle.
    /bin/ps -axww -o uid=,pid=,comm= | awk -v uid="$UID" -v installed="$INSTALLED_APP" '
        {owner=$1; pid=$2; sub(/^[[:space:]]*[0-9]+[[:space:]]+[0-9]+[[:space:]]+/, ""); path=$0;
         if(path~/\/(CloudDrive|CloudDriveFileProvider|CloudDriveQuickAction)$/ || path~/^(CloudDrive|CloudDriveFileProvider|CloudDriveQuickAction)$/) {
            if(owner==uid) print pid "\t" path;
            else if(index(path,installed "/")==1 || path !~ /^\//) print pid "\t" "foreign-user:" path
         }}'
}
is_quiet() {
    local active
    active=$(processes) || return 1
    [[ -z "$active" ]]
}
# Return failure on an unexpected program or unprovable mapped identity. No
# generic pgrep/killall operations; other applications and Finder remain alone.
verify_running() {
    local app=$1 list pid path i expected found main_count=0
    list=$(processes) || return 1
    while IFS=$'\t' read -r pid path; do
        [[ -n "$pid" ]] || continue
        found=0
        for i in 0 1 2; do
            expected=$(exe_path "$app" "$i")
            if [[ "$path" == "$expected" ]]; then
                loaded_identity_matches "$pid" "$expected" || { echo "Stale or unprovable process image: PID $pid ($path)" >&2; return 1; }
                found=1
                if [[ $i == 0 ]]; then main_count=$((main_count+1)); fi
                break
            fi
        done
        [[ $found == 1 ]] || { echo "Unexpected CloudDrive process: PID $pid ($path)" >&2; return 1; }
    done <<< "$list"
    [[ $main_count -le 1 ]] || { echo 'Multiple CloudDrive main processes detected.' >&2; return 1; }
    if [[ "$2" == require-main ]]; then [[ $main_count == 1 ]] || return 1; fi
}
stop_verified_processes() {
    local app=$1 attempt list pid path i expected
    for attempt in 1 2 3; do
        verify_running "$app" optional-main || return 1
        list=$(processes) || return 1
        if [[ -z "$list" ]]; then
            /bin/sleep 1
            is_quiet && return 0
            continue
        fi
        while IFS=$'\t' read -r pid path; do
            [[ -n "$pid" ]] || continue
            # Revalidate immediately before sending the graceful signal.
            for i in 0 1 2; do
                expected=$(exe_path "$app" "$i")
                if [[ "$path" == "$expected" ]]; then
                    loaded_identity_matches "$pid" "$expected" || return 1
                    /bin/kill -TERM "$pid" || return 1
                    break
                fi
            done
        done <<< "$list"
        /bin/sleep 2
    done
    is_quiet || { echo 'CloudDrive extension did not reach quiescence; close Finder windows and retry later.' >&2; return 1; }
}

# The signed candidate CLI does a strictly read-only state check and performs
# the owner-checked maintenance-marker protocol. Do not run a CLI from a
# legacy app which doesn't advertise this protocol in its signed Info.plist.
# Timeouts terminate only our child CLI; they never kill a working extension.
run_cli() {
    local app=$1 marker=$2; shift 2
    local child elapsed status log
    log=$(/usr/bin/mktemp "$WORK/cli.XXXXXX") || return 1
    LAST_CLI_LOG=$log
    "$(exe_path "$app" 0)" "$@" > "$log" 2>&1 &
    child=$!
    for elapsed in {1..60}; do
        if ! /bin/kill -0 "$child" 2>/dev/null; then break; fi
        /bin/sleep 1
    done
    if /bin/kill -0 "$child" 2>/dev/null; then
        /bin/kill -TERM "$child" 2>/dev/null || true
        /bin/sleep 2
        /bin/kill -KILL "$child" 2>/dev/null || true
        wait "$child" 2>/dev/null || true
        echo "Upgrade CLI timed out: $1; diagnostic saved in $log" >&2
        return 1
    fi
    status=0; wait "$child" || status=$?
    if [[ $status != 0 ]]; then
        echo "Upgrade CLI rejected: $1 (exit $status); diagnostic saved in $log" >&2
        return 1
    fi
    if [[ "$marker" == DOMAIN_HASH ]]; then
        local evidence
        evidence=$(/usr/bin/grep -E '^CLOUDDRIVE_UPGRADE_DOMAINS_SHA256=[0-9a-f]{64}$' "$log") || return 1
        [[ "$evidence" =~ ^CLOUDDRIVE_UPGRADE_DOMAINS_SHA256=[0-9a-f]{64}$ ]] || return 1
        LAST_DOMAIN_HASH=${evidence#*=}
    elif ! /usr/bin/grep -Fxq "$marker" "$log"; then
        echo "Upgrade CLI did not emit its success marker: $1; diagnostic saved in $log" >&2
        return 1
    fi
}

rollback_and_cleanup() {
    local status=$?
    trap - EXIT INT TERM HUP
    set +e
    if [[ $status != 0 && $SWAP_STARTED == 1 && $RELEASE_STARTED == 0 && -d "$WORK/previous-app.backup" ]]; then
        MOVED_OLD=1
        # Filesystem evidence avoids a signal between mv and its flag update.
        # Marker is still held; no normal candidate launch or migration has
        # occurred. Preserve only a proven candidate and restore the old app.
        local rollback_safe=1 observed_image=''
        if [[ -e "$INSTALLED_APP" || -L "$INSTALLED_APP" ]]; then
            observed_image=$(/usr/bin/stat -f '%d:%i' "$(exe_path "$INSTALLED_APP" 0)" 2>/dev/null) || rollback_safe=0
            [[ -n "$STAGED_IMAGE" && "$observed_image" == "$STAGED_IMAGE" && ! -L "$INSTALLED_APP" ]] || rollback_safe=0
            if [[ $rollback_safe == 1 ]]; then stop_verified_processes "$INSTALLED_APP" || rollback_safe=0; fi
            if [[ $rollback_safe == 1 ]]; then
                /bin/mv "$INSTALLED_APP" "$WORK/failed-app.backup" || rollback_safe=0
            fi
        fi
        if [[ $rollback_safe == 1 && ! -e "$INSTALLED_APP" && ! -L "$INSTALLED_APP" ]]; then
            /bin/mv "$WORK/previous-app.backup" "$INSTALLED_APP" || rollback_safe=0
            if [[ $rollback_safe == 1 ]]; then
                CLI_APP="$INSTALLED_APP"
                verify_old_trust "$INSTALLED_APP" && register_bundle "$INSTALLED_APP" || rollback_safe=0
                if [[ $rollback_safe == 1 && -n "$BEFORE_DOMAIN_HASH" ]]; then
                    run_cli "$INSTALLED_APP" DOMAIN_HASH --upgrade-domain-snapshot && [[ "$LAST_DOMAIN_HASH" == "$BEFORE_DOMAIN_HASH" ]] || rollback_safe=0
                fi
            fi
        else rollback_safe=0; fi
        if [[ $rollback_safe == 1 ]]; then
            MOVED_OLD=0
            printf '%s\n' 'Upgrade stopped; previous signed application restored. No database restored or removed.' >&2
        else
            printf '%s\n' 'Cannot prove safe rollback. Maintenance marker and both recoverable application paths are preserved; contact the maintainer.' >&2
        fi
    fi
    if [[ $MARKER_MAY_EXIST == 1 && $RELEASE_STARTED == 0 && $MOVED_OLD == 0 ]]; then
        if run_cli "$CLI_APP" CLOUDDRIVE_UPGRADE_RELEASE_OK --upgrade-release "$TOKEN" "$$"; then
            MARKER_MAY_EXIST=0
            if [[ $WAS_RUNNING == 1 ]]; then /usr/bin/open -a "$INSTALLED_APP" >/dev/null 2>&1 || true; fi
        else
            echo 'Maintenance release could not be verified; leave applications closed and contact the maintainer.' >&2
        fi
    fi
    if [[ $status != 0 && $RELEASE_STARTED == 1 ]]; then
        echo 'Post-release failure: do not automatically restore the old app or databases; data may already have changed. Previous app backup is retained.' >&2
    fi
    if [[ -n "$WORK" ]]; then printf 'Upgrade artifacts retained: %s\n' "$WORK" >&2; fi
    if [[ $MARKER_MAY_EXIST == 0 && -d "$LOCK_DIR" ]]; then
        /bin/rm -f "$LOCK_DIR/owner"; /bin/rmdir "$LOCK_DIR" || true
    elif [[ -d "$LOCK_DIR" ]]; then
        echo "Upgrade lock retained: $LOCK_DIR. Do not remove it manually." >&2
    fi
    exit "$status"
}

# Stale markers intentionally block startup. Recovery must be an independent
# explicit action: trust the installed binary, prove its health, and require
# its CLI to establish ESRCH for the recorded previous owner. Never remove
# an unreadable/corrupt marker or rollback a database from shell.
recover_marker() {
    local prior_owner consent
    [[ $EUID != 0 ]] || fail 'Recovery must run as the signed-in macOS account.'
    [[ -d "$INSTALLED_APP" && ! -L "$INSTALLED_APP" ]] || fail 'Installed App is absent. The old app backup may need verified manual recovery.'
    [[ -d "$LOCK_DIR" && ! -L "$LOCK_DIR" && -f "$LOCK_DIR/owner" && ! -L "$LOCK_DIR/owner" ]] || fail 'Missing or untrusted upgrade lock evidence; contact the maintainer.'
    prior_owner=$(sed -n 's/^pid=//p' "$LOCK_DIR/owner")
    [[ "$prior_owner" =~ ^[1-9][0-9]*$ ]] || fail 'Cannot identify the former upgrade owner.'
    if /bin/ps -p "$prior_owner" -o pid= | grep -q '[0-9]'; then fail 'A previous upgrade process may still be active; do not recover.'; fi
    unset CLOUDDRIVE_SIGNING_CONTINUITY_DIR
    if apple_development_bundle "$INSTALLED_APP"; then
        [[ -f "$SCRIPT_DIR/verify-development-launch.sh" ]] || fail 'Missing normal-launch verifier.'
        source "$SCRIPT_DIR/verify-development-launch.sh"
        bash "$VERIFY" "$INSTALLED_APP" --prepare
        DEVELOPMENT_MODE=1
    else
        bash "$VERIFY" "$INSTALLED_APP" --require-gatekeeper
    fi
    validate_bundle_metadata "$INSTALLED_APP"
    verify_running "$INSTALLED_APP" optional-main || fail 'Unexpected process image; leave recovery lock intact.'
    [[ "$(plist "$INSTALLED_APP" CloudDriveUpgradeProtocolVersion || true)" == 1 ]] || fail 'Installed App cannot validate an upgrade marker.'
    echo 'Recover only an abandoned marker after strict installed health checks. Previous application backups and all vault data remain untouched. Close CloudDrive Finder windows first.'
    printf 'Type RECOVER to continue / 输入 RECOVER 确认: '
    read -r consent || fail 'Recovery confirmation missing.'
    [[ "$consent" == RECOVER ]] || fail 'Recovery cancelled.'
    if ((DEVELOPMENT_MODE)); then
        if ! bash "$VERIFY" "$INSTALLED_APP" --require-gatekeeper; then development_launch_proof "$INSTALLED_APP"; fi
        trusted_after_launch "$INSTALLED_APP" "$DEVELOPMENT_PROOF" || fail 'Installed execution authorization unproven; lock retained.'
    fi
    WORK=$(/usr/bin/mktemp -d "$INSTALL_DIR/.CloudDrive-recovery.XXXXXX")
    run_cli "$INSTALLED_APP" CLOUDDRIVE_UPGRADE_HEALTH_OK --upgrade-health-check || fail 'Installed health could not be proven; lock retained.'
    run_cli "$INSTALLED_APP" CLOUDDRIVE_UPGRADE_RECOVER_OK --upgrade-recover || fail 'Abandoned owner or marker recovery could not be proven; lock retained.'
    /bin/rm -f "$LOCK_DIR/owner"
    /bin/rmdir "$LOCK_DIR" || fail "Marker recovered, but shell lock remains: $LOCK_DIR"
    echo "Abandoned upgrade marker recovered; all previous backups retained. Reopen CloudDrive normally. Diagnostics: $WORK"
}
if [[ $# == 1 && "$1" == --recover ]]; then recover_marker; exit 0; fi
while [[ ${1:-} == --no-finder-refresh || ${1:-} == --development-launch-check ]]; do
    if [[ "$1" == --no-finder-refresh ]]; then REFRESH_FINDER=0; else DEVELOPMENT_MODE=1; fi
    shift
done
verify_old_trust() {
    if ((DEVELOPMENT_MODE)); then trusted_after_launch "$1" "$OLD_DEVELOPMENT_PROOF"; else bash "$VERIFY" "$1" --require-gatekeeper; fi
}
verify_new_trust() {
    if ((DEVELOPMENT_MODE)); then trusted_after_launch "$1" "$NEW_DEVELOPMENT_PROOF"; else bash "$VERIFY" "$1" --require-gatekeeper; fi
}
[[ $# -le 1 ]] || fail 'Usage: upgrade.sh [--development-launch-check] [--no-finder-refresh] [/path/to/CloudDrive.app] | --recover'
[[ $EUID != 0 ]] || fail 'Do not run this upgrade as root; use the signed-in macOS account that owns the existing vault state.'
[[ -f "$VERIFY" && -f "$SCRIPT_DIR/verify-release-identity.sh" ]] || fail 'Incomplete package: missing trust/identity verifier.'
[[ -d "$INSTALLED_APP" && ! -L "$INSTALLED_APP" ]] || fail 'No normal installed CloudDrive application found. Use activate.sh for a first installation.'
CANDIDATE="${1:-$SCRIPT_DIR/CloudDrive.app}"
[[ -d "$CANDIDATE" ]] || fail "Candidate app not found: $CANDIDATE"
CANDIDATE="$(cd "$CANDIDATE" && pwd -P)"
[[ "$(basename "$CANDIDATE")" == CloudDrive.app && ! "$CANDIDATE" -ef "$INSTALLED_APP" ]] || fail 'Supply a separate, complete candidate CloudDrive.app.'
unset CLOUDDRIVE_SIGNING_CONTINUITY_DIR
if apple_development_bundle "$INSTALLED_APP" && apple_development_bundle "$CANDIDATE"; then DEVELOPMENT_MODE=1; fi
if ((DEVELOPMENT_MODE)); then
    [[ -f "$SCRIPT_DIR/verify-development-launch.sh" ]] || fail 'Missing normal-launch verifier.'
    source "$SCRIPT_DIR/verify-development-launch.sh"
    bash "$VERIFY" "$INSTALLED_APP" --prepare
    bash "$VERIFY" "$CANDIDATE" --prepare
else
    bash "$VERIFY" "$INSTALLED_APP" --require-gatekeeper
    bash "$VERIFY" "$CANDIDATE" --require-gatekeeper
fi
validate_bundle_metadata "$INSTALLED_APP"
validate_bundle_metadata "$CANDIDATE"
old_short=$(plist "$INSTALLED_APP" CFBundleShortVersionString); old_build=$(plist "$INSTALLED_APP" CFBundleVersion)
new_short=$(plist "$CANDIDATE" CFBundleShortVersionString); new_build=$(plist "$CANDIDATE" CFBundleVersion)
[[ "$(version_cmp "$new_short" "$old_short")" =~ ^(0|1)$ && "$(version_cmp "$new_build" "$old_build")" == 1 ]] || fail "Refusing equal/reused build or downgrade: $old_short ($old_build) -> $new_short ($new_build)."
[[ "$(plist "$CANDIDATE" CloudDriveUpgradeProtocolVersion || true)" == 1 ]] || fail 'Candidate requires upgrade protocol 1.'
[[ "$(plist "$INSTALLED_APP" CloudDriveUpgradeProtocolVersion || true)" == 1 ]] || fail 'Installed version lacks the maintenance-lock protocol; automatic replacement is unsafe. Contact the maintainer for a verified, one-time legacy migration.'
verify_running "$INSTALLED_APP" optional-main || fail 'Existing application/extension process identity is not proven. Close other installations and retry.'
if verify_running "$INSTALLED_APP" require-main; then WAS_RUNNING=1; fi
if old_menu=$(menu_fingerprint "$INSTALLED_APP") && new_menu=$(menu_fingerprint "$CANDIDATE"); then
    if [[ "$old_menu" != "$new_menu" ]]; then MENU_CHANGED=1; fi
else
    echo 'Could not compare menu declarations; Finder will not be restarted automatically.' >&2
fi
printf 'CloudDrive upgrade: %s (%s) -> %s (%s)\n' "$old_short" "$old_build" "$new_short" "$new_build"
echo 'Close all CloudDrive Finder windows and finish all file operations on all volumes. The upgrader will verify idle CloudDrive state, gracefully stop only verified CloudDrive processes, and preserve the previous application. No fileproviderd restart or domain removal.'
echo '请关闭 CloudDrive 访达窗口并确认所有磁盘上的文件操作均已完成。不会重启 fileproviderd 或删除虚拟盘。'
if [[ $MENU_CHANGED == 1 && $REFRESH_FINDER == 1 ]]; then
    echo 'Finder menu/decoration declarations changed. With idle state proven, the updater will gracefully relaunch your Finder once. Confirm no unrelated Finder copy/move operations are active; use --no-finder-refresh to opt out.'
    echo '检测到访达菜单声明变化：确认没有任何其他访达复制/移动操作后，将仅重启当前用户访达一次；可加 --no-finder-refresh 跳过。'
fi
printf 'Type UPGRADE to continue / 输入 UPGRADE 确认: '
read -r consent || fail 'Upgrade confirmation missing.'
[[ "$consent" == UPGRADE ]] || fail 'Upgrade cancelled.'
if ((DEVELOPMENT_MODE)); then
    if ! bash "$VERIFY" "$INSTALLED_APP" --require-gatekeeper; then
        development_launch_proof "$INSTALLED_APP"
        OLD_DEVELOPMENT_PROOF="$DEVELOPMENT_PROOF"
    fi
    verify_old_trust "$INSTALLED_APP" || fail 'Existing application launch authorization unproven.'
fi
/bin/mkdir "$LOCK_DIR" || fail "Existing upgrade lock (use explicit --recover only after verifying owner is gone) or Applications is not writable: $LOCK_DIR"
trap rollback_and_cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
WORK=$(/usr/bin/mktemp -d "$INSTALL_DIR/.CloudDrive-upgrade.XXXXXX")
TOKEN=$(/usr/bin/uuidgen)
printf 'pid=%s\nwork=%s\ntoken=%s\n' "$$" "$WORK" "$TOKEN" > "$LOCK_DIR/owner"
mkdir "$WORK/requirements" "$WORK/staged"
for i in 0 1 2; do
    part=$(component "$INSTALLED_APP" "${components[$i]}")
    requirement="$WORK/requirements/$(basename "$part").requirement"
    /usr/bin/codesign -d -r- "$part" 2>&1 | sed -n 's/^designated => //p' > "$requirement"
    [[ -s "$requirement" ]] || fail "Could not capture existing designated identity: $part"
done
export CLOUDDRIVE_SIGNING_CONTINUITY_DIR="$WORK/requirements"
STAGED="$WORK/staged/CloudDrive.app"
# ditto preserves signed bundle resources, quarantine and other metadata.
/usr/bin/ditto "$CANDIDATE" "$STAGED"
if ((DEVELOPMENT_MODE)); then bash "$VERIFY" "$STAGED" --prepare; else bash "$VERIFY" "$STAGED" --require-gatekeeper; fi
validate_bundle_metadata "$STAGED"
STAGED_IMAGE=$(/usr/bin/stat -f '%d:%i' "$(exe_path "$STAGED" 0)")
[[ "$(plist "$STAGED" CFBundleShortVersionString)" == "$new_short" && "$(plist "$STAGED" CFBundleVersion)" == "$new_build" && "$(plist "$STAGED" CloudDriveUpgradeProtocolVersion)" == 1 ]] || fail 'Staged candidate metadata changed.'
if ((DEVELOPMENT_MODE)); then CLI_APP="$INSTALLED_APP"; else CLI_APP="$STAGED"; fi
run_cli "$CLI_APP" CLOUDDRIVE_UPGRADE_PREFLIGHT_OK --upgrade-preflight || fail 'Preflight rejected the existing state; no replacement performed.'
# Acquisition may succeed before a crash or a lost response. Attempt the
# owner-keyed release on any uncertain result; never remove a marker by hand.
MARKER_MAY_EXIST=1
run_cli "$CLI_APP" CLOUDDRIVE_UPGRADE_ACQUIRE_OK --upgrade-acquire "$TOKEN" "$$" || fail 'Could not establish the maintenance marker.'
run_cli "$CLI_APP" CLOUDDRIVE_UPGRADE_PREFLIGHT_OK --upgrade-preflight || fail 'State changed before maintenance; no replacement performed.'
stop_verified_processes "$INSTALLED_APP" || fail 'CloudDrive processes cannot be stopped safely; no replacement performed.'
run_cli "$CLI_APP" CLOUDDRIVE_UPGRADE_PREFLIGHT_OK --upgrade-preflight || fail 'Quiescent-state preflight failed; no replacement performed.'
run_cli "$INSTALLED_APP" DOMAIN_HASH --upgrade-domain-snapshot || fail 'Existing File Provider domains could not be verified; no replacement performed.'
BEFORE_DOMAIN_HASH="$LAST_DOMAIN_HASH"
is_quiet || fail 'CloudDrive process restarted before replacement; retry later.'
# Same-volume renames retain a rollback app. Trap restores it only before
# unlocking, and only if the maintenance marker and same-schema checks hold.
SWAP_STARTED=1
/bin/mv "$INSTALLED_APP" "$WORK/previous-app.backup"
MOVED_OLD=1
[[ ! -e "$INSTALLED_APP" && ! -L "$INSTALLED_APP" ]] || fail 'Installation path was recreated unexpectedly.'
/bin/mv "$STAGED" "$INSTALLED_APP"
PLACED_NEW=1
CLI_APP="$INSTALLED_APP"
if ((DEVELOPMENT_MODE)); then
    if ! bash "$VERIFY" "$INSTALLED_APP" --require-gatekeeper; then
        development_launch_proof "$INSTALLED_APP"
        NEW_DEVELOPMENT_PROOF="$DEVELOPMENT_PROOF"
    fi
fi
verify_new_trust "$INSTALLED_APP"
validate_bundle_metadata "$INSTALLED_APP"
run_cli "$CLI_APP" CLOUDDRIVE_UPGRADE_HEALTH_OK --upgrade-health-check || fail 'Installed candidate health check failed.'
register_bundle "$INSTALLED_APP" || fail 'Installed extension selection could not be confirmed.'
run_cli "$CLI_APP" DOMAIN_HASH --upgrade-domain-snapshot || fail 'Updated File Provider domain snapshot could not be verified.'
[[ "$LAST_DOMAIN_HASH" == "$BEFORE_DOMAIN_HASH" ]] || fail 'Existing File Provider domain identities changed before release.'
verify_running "$INSTALLED_APP" optional-main || fail 'Unexpected or stale process image observed before release.'
if [[ $MENU_CHANGED == 1 ]]; then
    if [[ $REFRESH_FINDER == 1 ]]; then
        run_cli "$CLI_APP" CLOUDDRIVE_UPGRADE_HEALTH_OK --upgrade-health-check || fail 'Idle state could not be verified before Finder refresh.'
        if ! refresh_finder_once; then echo 'Finder refresh was not confirmed; after upgrade, save/finish other work and relaunch Finder manually if menus are stale.' >&2; fi
        verify_running "$INSTALLED_APP" optional-main || fail 'Unexpected process after Finder refresh.'
    else
        echo 'Finder refresh skipped by request. Relaunch Finder after finishing other file operations if its menus are stale.'
    fi
fi
# Ensure that refreshing Finder did not change plugin selection or domains.
selected_plugin "${bundle_ids[1]}" "$(component "$INSTALLED_APP" "${components[1]}")" 1 || fail 'File Provider selection changed before release.'
selected_plugin "${bundle_ids[2]}" "$(component "$INSTALLED_APP" "${components[2]}")" 0 || fail 'Quick Action selection changed before release.'
run_cli "$CLI_APP" DOMAIN_HASH --upgrade-domain-snapshot || fail 'Final domain snapshot unavailable before release.'
[[ "$LAST_DOMAIN_HASH" == "$BEFORE_DOMAIN_HASH" ]] || fail 'Existing File Provider domain identities changed before release.'
# From this point on, the release may allow data changes. Never auto-rollback
# any app or database on a launch, plugin, or health failure after this point.
RELEASE_STARTED=1
run_cli "$CLI_APP" CLOUDDRIVE_UPGRADE_RELEASE_OK --upgrade-release "$TOKEN" "$$" || fail 'Maintenance marker release could not be verified.'
MARKER_MAY_EXIST=0
/usr/bin/open -a "$INSTALLED_APP" || fail 'Could not launch the updated application.'
for i in {1..15}; do
    verify_running "$INSTALLED_APP" optional-main || fail 'Unexpected loaded process identity after launch.'
    if verify_running "$INSTALLED_APP" require-main; then break; fi
    /bin/sleep 1
done
verify_running "$INSTALLED_APP" require-main || fail 'Updated main application did not remain running.'
selected_plugin "${bundle_ids[1]}" "$(component "$INSTALLED_APP" "${components[1]}")" 1 || fail 'The active File Provider registration changed unexpectedly.'
selected_plugin "${bundle_ids[2]}" "$(component "$INSTALLED_APP" "${components[2]}")" 0 || fail 'The active Quick Action registration changed unexpectedly.'
run_cli "$INSTALLED_APP" DOMAIN_HASH --upgrade-domain-snapshot || fail 'Post-launch File Provider domain snapshot unavailable.'
[[ "$LAST_DOMAIN_HASH" == "$BEFORE_DOMAIN_HASH" ]] || fail 'File Provider domain identities changed after normal startup; no automatic rollback performed.'
verify_running "$INSTALLED_APP" require-main || fail 'Updated main process could not be confirmed after domain snapshot.'
echo 'Existing File Provider domain identifiers verified unchanged before and after upgrade.'
if ! processes | grep -q 'CloudDriveFileProvider$'; then
    echo 'File Provider registration verified; no live File Provider process yet. Open an existing mounted library in Finder to trigger it.'
fi
printf 'Upgrade complete: %s (%s). Previous signed application is retained at %s/previous-app.backup.\n' "$new_short" "$new_build" "$WORK"
echo 'Existing domains and local data have not been removed. Finder status is not inferred from registration alone; open the library to observe its live state.'
