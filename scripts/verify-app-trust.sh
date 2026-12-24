#!/bin/bash
set -euo pipefail

# Integrity, signer trust/revocation, and Gatekeeper execution authorization
# are different checks. A valid unnotarized Apple Development candidate may
# be packaged/copied for development, never treated as Gatekeeper-approved.
app=${1:?Usage: verify-app-trust.sh /path/to/CloudDrive.app [--prepare|--require-gatekeeper]}
mode=${2:---prepare}
[[ "$mode" == --prepare || "$mode" == --require-gatekeeper ]] || exit 2
team=5M96Q46T25
if [[ ! -d "$app" ]]; then
    echo "CloudDrive application bundle not found: $app" >&2
    exit 1
fi
if ! /usr/bin/codesign --verify --deep --strict "$app"; then
    echo "Invalid code signature: refusing to install or activate." >&2
    exit 1
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
kind=''
leaf_hash=''
for component in "$app" "$app/Contents/PlugIns/CloudDriveFileProvider.appex" "$app/Contents/PlugIns/CloudDriveQuickAction.appex"; do
    if [[ ! -d "$component" ]]; then
        echo "Missing signed application component: $component" >&2
        exit 1
    fi
    info=$(/usr/bin/codesign -dv --verbose=4 "$component" 2>&1)
    actual=$(printf '%s\n' "$info" | awk -F= '/^TeamIdentifier=/{print $2}')
    if [[ "$actual" != "$team" ]]; then
        echo "Signer Team mismatch for $(basename "$component"); expected $team." >&2
        exit 1
    fi
    case $(printf '%s\n' "$info" | sed -n 's/^Authority=//p' | head -1) in
        'Apple Development:'*) this_kind=development ;;
        'Developer ID Application:'*) this_kind=developer-id ;;
        *) echo "Unsupported signature class: $(basename "$component")" >&2; exit 1 ;;
    esac
    if [[ -n "$kind" && "$kind" != "$this_kind" ]]; then
        echo "Mismatched signature classes in application bundle." >&2; exit 1
    fi
    kind=$this_kind
    prefix="$work/$(basename "$component").cert"
    /usr/bin/codesign -d --extract-certificates="$prefix" "$component" >/dev/null 2>&1
    [[ -s "${prefix}0" && -s "${prefix}1" ]] || { echo "Incomplete signing certificate chain." >&2; exit 1; }
    hash=$(/usr/bin/shasum -a 256 "${prefix}0" | awk '{print $1}')
    if [[ -n "$leaf_hash" && "$hash" != "$leaf_hash" ]]; then
        echo "Signer certificate does not match the main app." >&2; exit 1
    fi
    if [[ -z "$leaf_hash" ]]; then
        # Positive revocation proof required. These are public certificates
        # embedded in the code signature, not private keys or stored secrets.
        if ! /usr/bin/security verify-cert -c "${prefix}0" -c "${prefix}1" -p codeSign -R ocsp -R require; then
            echo "Certificate revoked, invalid or trust unavailable; refusing preparation." >&2
            exit 1
        fi
        leaf_hash=$hash
    fi
done
# Every development release must retain the existing designated identities.
# A different account/type/Team is a migration, not a routine upgrade.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
bash "$SCRIPT_DIR/verify-release-identity.sh" "$app"
# Shared App Group is required for the app and File Provider, and the sandbox
# entitlement must remain present on all three signed executables.
for component in "$app" "$app/Contents/PlugIns/CloudDriveFileProvider.appex"; do
    /usr/bin/codesign --verify --strict -R='entitlement["com.apple.security.application-groups"] = "5M96Q46T25.group.net.aabg.CloudDrive" and entitlement["com.apple.security.app-sandbox"] exists' "$component"
done
/usr/bin/codesign --verify --strict -R='entitlement["com.apple.security.app-sandbox"] exists' "$app/Contents/PlugIns/CloudDriveQuickAction.appex"

# Optional previous signing requirements must be satisfied by the new code.
# They can be captured safely with codesign -d -r-; no Keychain reads needed.
if [[ -n "${CLOUDDRIVE_SIGNING_CONTINUITY_DIR:-}" ]]; then
    for component in "$app" "$app/Contents/PlugIns/CloudDriveFileProvider.appex" "$app/Contents/PlugIns/CloudDriveQuickAction.appex"; do
        name=$(basename "$component")
        req="$CLOUDDRIVE_SIGNING_CONTINUITY_DIR/$name.requirement"
        [[ -s "$req" ]] || { echo "Missing saved identity requirement for $name" >&2; exit 1; }
        if ! /usr/bin/codesign --verify --strict -R="$(cat "$req")" "$component"; then
            echo "Signing identity changed; stop before replacing an existing encrypted database owner." >&2
            exit 1
        fi
    done
fi
if assessment=$(/usr/sbin/spctl --assess --type execute --verbose=4 "$app" 2>&1); then
    printf '%s\n' "$assessment"
    echo "Gatekeeper accepted CloudDrive."
    exit 0
fi
printf '%s\n' "$assessment" >&2
# Never treat an actual revocation, malicious-code, damaged-signature, or
# assessment error as a routine non-notarized developer build.
if printf '%s\n' "$assessment" | grep -Eiq 'CSSMERR|revoked|malware|malicious|damaged|invalid|internal error|cannot assess|not trusted'; then
    echo "Gatekeeper reported a security or assessment error; refusing preparation." >&2
    exit 1
fi
if [[ "$mode" == --prepare && "$kind" == development ]] && printf '%s\n' "$assessment" | grep -Eq ': rejected[[:space:]]*$'; then
    echo "Valid, non-revoked Apple Development candidate; NOT Gatekeeper-approved for launch. Preserve quarantine; normal macOS user authorization is required if blocked."
    exit 0
fi
echo "Gatekeeper has not authorized execution. Stop before automatic activation." >&2
exit 1
