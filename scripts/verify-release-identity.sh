#!/bin/bash
set -euo pipefail

# Immutable identity of existing CloudDrive installations (Apple Development).
# Fingerprints are SHA-256 of Apple's compiled designated requirements, not
# of certificate serial numbers or complete certificates. A same-identity
# certificate renewal leaves these unchanged. No raw account names are stored.
# Identity comparison alone does NOT establish certificate trust or revocation.
app=${1:?Usage: verify-release-identity.sh /path/to/CloudDrive.app}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
check() {
    local component=$1 identifier=$2 expected=$3 raw actual info team
    [[ -d "$component" ]] || { echo "Missing application component: $(basename "$component")" >&2; exit 1; }
    info=$(/usr/bin/codesign -dv --verbose=4 "$component" 2>&1)
    actual=$(printf '%s\n' "$info" | awk -F= '/^Identifier=/{print $2}')
    team=$(printf '%s\n' "$info" | awk -F= '/^TeamIdentifier=/{print $2}')
    [[ "$actual" == "$identifier" && "$team" == 5M96Q46T25 ]] || {
        echo "Bundle identifier or Team changed: $(basename "$component"). Requires explicit data migration; stopping." >&2; exit 1;
    }
    raw=$(/usr/bin/codesign -d -r- "$component" 2>&1 | sed -n 's/^designated => //p')
    [[ -n "$raw" ]] || { echo "No designated identity requirement: $(basename "$component")" >&2; exit 1; }
    /usr/bin/csreq -r "=$raw" -b "$work/requirement.bin" >/dev/null 2>&1
    actual=$(/usr/bin/shasum -a 256 "$work/requirement.bin" | awk '{print $1}')
    [[ "$actual" == "$expected" ]] || {
        echo "Designated signing identity changed: $(basename "$component"). Restore the existing signing identity or explicitly migrate protected data; stopping." >&2; exit 1;
    }
    rm -f "$work/requirement.bin"
}
check "$app" net.aabg.CloudDrive 2336b9a78e42ec429e836f72ad3b81e3c527e757376f919d771378d2a4744d8f
check "$app/Contents/PlugIns/CloudDriveFileProvider.appex" net.aabg.CloudDrive.CloudDriveFileProvider 19be2ccde3c3a3af7c342ed9ed44404be6dc99647fb364da2352af5194b6e619
check "$app/Contents/PlugIns/CloudDriveQuickAction.appex" net.aabg.CloudDrive.QuickAction 101d525a86406af60c39c201c04b91add18df842ab167ce9104eab745180aa7f
printf '%s\n' 'Existing release signing identity matches all three components (identity only, not certificate trust).'
