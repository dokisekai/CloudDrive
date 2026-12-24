#!/bin/bash
# Entry-point regression with synthetic plist data and fake binaries only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
work=$(mktemp -d); work=$(cd "$work" && pwd -P)
trap 'rm -rf "$work"' EXIT
bash -n "$SCRIPT_DIR/migrate-v0.1.1.sh"
mkdir -p "$work/installed/CloudDrive.app/Contents/MacOS" "$work/old/CloudDrive.app" "$work/old/data" "$work/release" "$work/bin"
export LEGACY_FIXTURE="$work"
python3 - "$SCRIPT_DIR/migrate-v0.1.1.sh" "$work" <<'PY'
from pathlib import Path
import plistlib, sys, hashlib
source=Path(sys.argv[1]).read_text(); root=Path(sys.argv[2])
for old,new in [('INSTALLED_APP="/Applications/CloudDrive.app"',f'INSTALLED_APP="{root}/installed/CloudDrive.app"'),('/usr/bin/pgrep',str(root/'bin/pgrep')),('/dev/tty','/dev/stdin')]:
    assert old in source; source=source.replace(old,new)
(root/'release/migrate-v0.1.1.sh').write_text(source)
synthetic=b'[{"mock":"not-a-real-secret"}]'
(root/'old/prefs.plist').write_bytes(plistlib.dumps({'saved_vaults':synthetic,'ignored':'must-not-import'}))
(root/'expected.sha256').write_text(hashlib.sha256(synthetic).hexdigest())
(root/'installed/CloudDrive.app/Contents/Info.plist').write_bytes(plistlib.dumps({'CloudDriveUpgradeProtocolVersion':1}))
PY
# Preserve full original old plist bytes for comparison without printing them.
cp "$work/old/prefs.plist" "$work/original.plist"
cat > "$work/bin/pgrep" <<'STUB'
#!/bin/bash
[[ ${FIXTURE_CASE:-} == running ]] && exit 0
[[ ${FIXTURE_CASE:-} == process-error ]] && exit 2
exit 1
STUB
cat > "$work/release/verify-app-trust.sh" <<'STUB'
#!/bin/bash
[[ "$1" == "$LEGACY_FIXTURE/installed/CloudDrive.app" && "$2" == --require-gatekeeper ]] || exit 88
printf 'trust\n' >> "$LEGACY_FIXTURE/events"
[[ ${FIXTURE_CASE:-} != untrusted ]]
STUB
: > "$work/release/verify-release-identity.sh"
cat > "$work/release/inspect-legacy-v0.1.1.sh" <<'STUB'
#!/bin/bash
[[ "$#" == 6 && "$1" == --old-app && "$2" == "$LEGACY_FIXTURE/old/CloudDrive.app" && "$3" == --config-plist && "$4" == "$LEGACY_FIXTURE/old/prefs.plist" && "$5" == --data-root && "$6" == "$LEGACY_FIXTURE/old/data" ]] || exit 88
printf 'inspect\n' >> "$LEGACY_FIXTURE/events"
[[ ${FIXTURE_CASE:-} != unsafe-old ]] || exit 1
[[ ${FIXTURE_CASE:-} != unsafe-after-gate || ! -f "$LEGACY_FIXTURE/marker" ]] || exit 1
printf '%s\n' 'direct_upgrade=refused' 'legacy_inspection=eligible_for_metadata_import_only vaults=1'
STUB
cat > "$work/installed/CloudDrive.app/Contents/MacOS/CloudDrive" <<'STUB'
#!/bin/bash
set -eu
root="$LEGACY_FIXTURE"
printf '%s\n' "$1" >> "$root/events"
case "$1" in
    --legacy-plan-v0.1.1|--legacy-import-v0.1.1)
        test "$(/usr/bin/shasum -a 256 | awk '{print $1}')" == "$(cat "$root/expected.sha256")"
        ;;
esac
case "$1" in
    --legacy-plan-v0.1.1)
        [[ $# == 1 ]] || exit 88
        if [[ ${FIXTURE_CASE:-} == plan-fail ]]; then exit 1; fi
        if [[ ${FIXTURE_CASE:-} == count-mismatch ]]; then echo 'CLOUDDRIVE_LEGACY_PLAN_OK count=2'; exit 0; fi
        if [[ ${FIXTURE_CASE:-} == mutate-after-plan && ! -f "$root/marker" ]]; then printf '\n' >> "$root/old/prefs.plist"; fi
        echo 'CLOUDDRIVE_LEGACY_PLAN_OK count=1'
        ;;
    --upgrade-acquire)
        [[ $# == 3 && -n "$2" && "$3" =~ ^[0-9]+$ ]] || exit 88
        [[ ${FIXTURE_CASE:-} != acquire-fail ]] || exit 1
        printf '%s\n' "$2:$3" > "$root/marker"; echo 'CLOUDDRIVE_UPGRADE_ACQUIRE_OK'
        ;;
    --legacy-import-v0.1.1)
        [[ $# == 4 && "$2" == --confirm-import && "$(cat "$root/marker")" == "$3:$4" ]] || exit 88
        [[ ${FIXTURE_CASE:-} != import-fail ]] || exit 1
        [[ ${FIXTURE_CASE:-} != wrong-import-count ]] || { echo 'CLOUDDRIVE_LEGACY_IMPORT_OK count=2'; exit 0; }
        : > "$root/imported"; echo 'CLOUDDRIVE_LEGACY_IMPORT_OK count=1'
        ;;
    --upgrade-release)
        [[ $# == 3 && -f "$root/marker" && "$(cat "$root/marker")" == "$2:$3" ]] || exit 88
        [[ ${FIXTURE_CASE:-} != release-fail ]] || exit 1
        rm "$root/marker"; echo 'CLOUDDRIVE_UPGRADE_RELEASE_OK'
        ;;
    *) exit 88 ;;
esac
STUB
chmod +x "$work/bin/pgrep" "$work/installed/CloudDrive.app/Contents/MacOS/CloudDrive"
args=(--old-app "$work/old/CloudDrive.app" --config-plist "$work/old/prefs.plist" --data-root "$work/old/data")
run_case() {
    local name=$1 confirm=$2 expected=$3 import_called=$4 marker_left=${5:-0} rc=0
    cp "$work/original.plist" "$work/old/prefs.plist"
    : > "$work/events"; rm -f "$work/imported" "$work/marker"
    printf '%s\n' "$confirm" | env FIXTURE_CASE="$name" bash "$work/release/migrate-v0.1.1.sh" "${args[@]}" > "$work/output" 2>&1 || rc=$?
    if [[ "$expected" == success ]]; then [[ "$rc" == 0 && -f "$work/imported" ]]; else [[ "$rc" != 0 ]]; fi
    if [[ "$import_called" == 1 ]]; then grep -Fxq -- --legacy-import-v0.1.1 "$work/events"; else ! grep -Fxq -- --legacy-import-v0.1.1 "$work/events"; fi
    if [[ "$marker_left" == 1 ]]; then [[ -f "$work/marker" ]]; else [[ ! -e "$work/marker" ]]; fi
    ! grep -qE 'not-a-real-secret|must-not-import' "$work/output"
    if [[ "$name" != mutate-after-plan ]]; then cmp "$work/original.plist" "$work/old/prefs.plist"; fi
    echo "PASS $name"
}
run_case success MIGRATE success 1
[[ "$(grep -Fxc inspect "$work/events")" == 2 && "$(grep -Fxc -- --legacy-plan-v0.1.1 "$work/events")" == 2 ]]
run_case cancelled CANCEL fail 0
run_case untrusted MIGRATE fail 0
run_case running MIGRATE fail 0
run_case process-error MIGRATE fail 0
run_case unsafe-old MIGRATE fail 0
run_case plan-fail MIGRATE fail 0
run_case count-mismatch MIGRATE fail 0
run_case mutate-after-plan MIGRATE fail 0
run_case acquire-fail MIGRATE fail 0
run_case unsafe-after-gate MIGRATE fail 0
run_case import-fail MIGRATE fail 1
run_case wrong-import-count MIGRATE fail 1
run_case release-fail MIGRATE fail 1 1
echo 'Legacy migration entry-point synthetic fixtures passed; no actual migration or application launch.'
