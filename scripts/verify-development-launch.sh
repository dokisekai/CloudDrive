#!/bin/bash
# Normal LaunchServices authorization, never a substitute for signature integrity.
# Proof is scoped to this invocation and the actual signed bundle/executable inode.
development_fingerprint() {
    local app=$1 cli="$1/Contents/MacOS/CloudDrive"
    local component details hash inode
    for component in "$app" "$app/Contents/PlugIns/CloudDriveFileProvider.appex" "$app/Contents/PlugIns/CloudDriveQuickAction.appex"; do
        details=$(/usr/bin/codesign -dv --verbose=4 "$component" 2>&1) || return 1
        hash=$(printf '%s\n' "$details" | /usr/bin/awk -F= '/^CDHash=/{print $2}')
        inode=$(/usr/bin/stat -f '%d:%i' "$component") || return 1
        [[ "$hash" =~ ^[a-fA-F0-9]{40}$ && "$inode" =~ ^[0-9]+:[0-9]+$ ]] || return 1
        printf '%s:%s\n' "$hash" "$inode"
    done
    /usr/bin/stat -f '%d:%i' "$cli"
}
development_launch_proof() {
    local app=$1 cli="$1/Contents/MacOS/CloudDrive"
    local details nonce pid attempt node dev exact found signature
    bash "$VERIFY" "$app" --prepare || fail 'Invalid or revoked development signature.'
    details=$(/usr/bin/codesign -dv --verbose=4 "$app" 2>&1) || fail 'Cannot read signing identity.'
    [[ "$(printf '%s\n' "$details" | sed -n 's/^Authority=//p' | head -1)" == 'Apple Development:'* ]] || fail 'Normal launch check is only for verified Apple Development signing.'
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CloudDriveUpgradeProtocolVersion' "$app/Contents/Info.plist" 2>/dev/null)" == 1 ]] || fail 'Unsupported launch probe protocol.'
    /usr/bin/grep -aFq -- '--legacy-launch-probe' "$cli" || fail 'Signed build predates the read-only launch probe; contact the maintainer.'
    signature="$(development_fingerprint "$app")" || fail 'Cannot pin installed bundle.'
    nonce=$(/usr/bin/uuidgen)
    printf '%s\n' 'Launching a read-only probe through macOS. Approve any normal OS security dialog manually; do not lower security protections.'
    /usr/bin/open -n -a "$app" --args --legacy-launch-probe "$nonce" || fail 'Normal macOS launch refused. No application data changed.'
    node=$(/usr/bin/stat -f '%i' "$cli") || fail 'Missing installed executable.'
    dev=$(printf '0x%x' "$(/usr/bin/stat -f '%d' "$cli")") || fail 'Missing installed executable device.'
    found=0
    for ((attempt=0; attempt<45; attempt++)); do
        for pid in $(/usr/bin/pgrep -u "$UID" -x CloudDrive 2>/dev/null || true); do
            exact=$(/bin/ps -p "$pid" -o command=) || continue
            [[ "$exact" == "$cli --legacy-launch-probe $nonce" ]] || continue
            if /usr/sbin/lsof -a -p "$pid" -d txt -FfinD 2>/dev/null | /usr/bin/awk -v path="$cli" -v inode="$node" -v device="$dev" '/^f/{i="";d=""} /^i/{i=substr($0,2)} /^D/{d=substr($0,2)} /^n/ && substr($0,2)==path && i==inode && d==device{ok=1} END{exit !ok}'; then found=1; break; fi
        done
        ((found==0)) || break
        /bin/sleep 1
    done
    ((found==1)) || fail 'No verified normal launch observed. Do not bypass macOS protections; approve normally if offered, then retry.'
    for ((attempt=0; attempt<20; attempt++)); do
        if ! /bin/ps -p "$pid" -o command= | /usr/bin/grep -Fxq "$cli --legacy-launch-probe $nonce"; then break; fi
        /bin/sleep 1
    done
    [[ $attempt -lt 20 ]] || fail 'Launch probe did not exit.'
    [[ "$(development_fingerprint "$app")" == "$signature" ]] || fail 'Bundle changed during normal launch.'
    DEVELOPMENT_PROOF="$signature"
    printf '%s\n' 'Verified the exact development build launched through macOS and exited without starting application data services.'
}

trusted_after_launch() {
    local app=$1 proof=${2:-}
    if bash "$VERIFY" "$app" --require-gatekeeper; then return 0; fi
    [[ -n "$proof" ]] || return 1
    bash "$VERIFY" "$app" --prepare || return 1
    [[ "$(development_fingerprint "$app")" == "$proof" ]]
}
