#!/bin/bash
set -euo pipefail

# Register only a trusted, already-signed application. Never remove macOS
# quarantine/security metadata or locally replace the distribution signature.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALLED_APP="/Applications/CloudDrive.app"
fail() { printf '%s\n' "$*" >&2; exit 1; }
DEVELOPMENT_PROOF=""
# The installer and upgrader have distinct safety contracts. An existing
# different app is never replaced merely by a normal activation invocation.
if [[ ${1:-} == --upgrade ]]; then
    shift
    [[ -f "$SCRIPT_DIR/upgrade.sh" ]] || { echo "Missing upgrade.sh; extract the complete package." >&2; exit 1; }
    exec bash "$SCRIPT_DIR/upgrade.sh" "$@"
fi
# Explicit paths are intentional. Otherwise prefer the package next to this
# script, even if an older installed copy exists. Never silently activate it.
if [[ $# -gt 1 ]]; then
    echo "Usage: activate.sh [/path/to/CloudDrive.app]" >&2
    exit 2
elif [[ $# -eq 1 ]]; then
    TARGET_APP="$1"
elif [[ -d "$SCRIPT_DIR/CloudDrive.app" ]]; then
    TARGET_APP="$SCRIPT_DIR/CloudDrive.app"
elif [[ -d "$SCRIPT_DIR/../CloudDrive.app" ]]; then
    TARGET_APP="$SCRIPT_DIR/../CloudDrive.app"
else
    TARGET_APP="$INSTALLED_APP"
fi
if [[ ! -d "$TARGET_APP" ]]; then
    echo "未找到 CloudDrive.app / CloudDrive.app not found: $TARGET_APP" >&2
    exit 1
fi
TARGET_APP="$(cd "$TARGET_APP" && pwd -P)"

VERIFY="$SCRIPT_DIR/verify-app-trust.sh"
IDENTITY_VERIFY="$SCRIPT_DIR/verify-release-identity.sh"
if [[ ! -f "$VERIFY" || ! -f "$IDENTITY_VERIFY" ]]; then
    echo "安装包缺少安全校验脚本 / Missing trust/identity verifier; refusing activation." >&2
    exit 1
fi
# Verify before removing an old app, terminating processes, or registering.
bash "$VERIFY" "$TARGET_APP"
if [[ -L "$INSTALLED_APP" || ( -e "$INSTALLED_APP" && ! -d "$INSTALLED_APP" ) ]]; then
    echo "Unexpected installed application path; refusing activation: $INSTALLED_APP" >&2
    exit 1
fi

bundle_version() {
    local short build
    short=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$1/Contents/Info.plist" 2>/dev/null) || short='unknown'
    build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$1/Contents/Info.plist" 2>/dev/null) || build='unknown'
    printf '%s (build %s)' "$short" "$build"
}

if [[ -d "$INSTALLED_APP" ]]; then
    if [[ ! "$TARGET_APP" -ef "$INSTALLED_APP" ]]; then
        # Version strings can be identical across different builds. Require
        # byte-for-byte bundle content comparison, then independently verify
        # the installed copy including its own Gatekeeper status.
        if ! diff -qr "$TARGET_APP" "$INSTALLED_APP" >/dev/null 2>&1; then
            echo "已有不同的 CloudDrive；为保护保险库与未完成同步，本脚本不会覆盖、启动旧版或自动升级。" >&2
            echo "Different CloudDrive already installed; refusing replacement or silent activation." >&2
            printf '  Installed: %s\n  Candidate: %s\n' "$(bundle_version "$INSTALLED_APP")" "$(bundle_version "$TARGET_APP")" >&2
            echo "请先确认同步队列完成，再显式运行 bash activate.sh --upgrade；旧版没有安全维护协议时仍会拒绝，联系维护者。不支持直接拖放覆盖。" >&2
            echo "Wait for sync completion, then explicitly run bash activate.sh --upgrade. Legacy builds without the maintenance protocol still require a verified maintainer migration. Do not drag over the existing app." >&2
            echo "如仅需重新激活已安装的旧版 / To reactivate only the installed version explicitly:" >&2
            echo '  bash activate.sh /Applications/CloudDrive.app' >&2
            exit 1
        fi
    fi
    TARGET_APP="$INSTALLED_APP"
else
    # First installation only; no existing application is removed or replaced.
    /usr/bin/ditto "$TARGET_APP" "$INSTALLED_APP"
    TARGET_APP="$INSTALLED_APP"
fi
bash "$VERIFY" "$TARGET_APP"

# Normal development builds can be staged, but registration/start must wait
# for genuine macOS execution authorization. Never create an exception here.
if ! bash "$VERIFY" "$TARGET_APP" --require-gatekeeper; then
    [[ -f "$SCRIPT_DIR/verify-development-launch.sh" ]] || fail "Missing normal-launch verifier."
    source "$SCRIPT_DIR/verify-development-launch.sh"
    development_launch_proof "$TARGET_APP"
fi

EXT_PATH="$TARGET_APP/Contents/PlugIns/CloudDriveFileProvider.appex"
QUICK_ACTION_PATH="$TARGET_APP/Contents/PlugIns/CloudDriveQuickAction.appex"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$TARGET_APP"
pluginkit -a "$EXT_PATH"
pluginkit -a "$QUICK_ACTION_PATH"
pluginkit -e use -i net.aabg.CloudDrive.CloudDriveFileProvider 2>/dev/null || true
open -a "$TARGET_APP"
loaded_installed_main() {
    local exe="$TARGET_APP/Contents/MacOS/CloudDrive" inode device pid
    inode=$(/usr/bin/stat -f '%i' "$exe") || return 1
    device=$(printf '0x%x' "$(/usr/bin/stat -f '%d' "$exe")") || return 1
    for pid in $(/usr/bin/pgrep -u "$UID" -x CloudDrive 2>/dev/null || true); do
        if /usr/sbin/lsof -a -p "$pid" -d txt -FfinD 2>/dev/null | awk -v path="$exe" -v inode="$inode" -v device="$device" '
            /^f/{i="";d=""} /^i/{i=substr($0,2)} /^D/{d=substr($0,2)}
            /^n/ && substr($0,2)==path && i==inode && d==device{ok=1} END{exit !ok}'; then return 0; fi
    done
    return 1
}
selected_installed_plugin() {
    local id=$1 extension=$2
    /usr/bin/pluginkit -m -v -i "$id" | awk -F '\t' -v id="$id" -v extension="$extension" '
        index($1,id "(") && NF>=4 {count++; if($NF==extension) matched++} END{exit !(count==1 && matched==1)}'
}
for attempt in {1..15}; do
    if loaded_installed_main; then break; fi
    /bin/sleep 1
done
if [[ ! -d "$TARGET_APP" ]] || ! loaded_installed_main; then
    echo "CloudDrive did not remain installed and running; activation incomplete." >&2
    exit 1
fi
if [[ -n "$DEVELOPMENT_PROOF" ]]; then trusted_after_launch "$TARGET_APP" "$DEVELOPMENT_PROOF"; else bash "$VERIFY" "$TARGET_APP" --require-gatekeeper; fi
selected_installed_plugin net.aabg.CloudDrive.CloudDriveFileProvider "$EXT_PATH" || fail "File Provider registration does not resolve to the installed app."
selected_installed_plugin net.aabg.CloudDrive.QuickAction "$QUICK_ACTION_PATH" || fail "Quick Action registration does not resolve to the installed app."
echo "激活完成 / Activation complete."
