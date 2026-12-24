#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
work=$(mktemp -d)
work=$(cd "$work" && pwd -P)
trap 'rm -rf "$work"' EXIT
for script in verify-app-trust.sh verify-release-identity.sh activate.sh upgrade.sh install.sh package.sh; do
    bash -n "$SCRIPT_DIR/$script"
done
reject() {
    local output=$1; shift
    if "$@" > "$output" 2>&1; then
        echo "Untrusted sample unexpectedly accepted: $*" >&2
        exit 1
    fi
}
reject "$work/missing.log" bash "$SCRIPT_DIR/verify-app-trust.sh" "$work/missing.app"
mkdir -p "$work/unsigned.app"
reject "$work/unsigned.log" bash "$SCRIPT_DIR/verify-app-trust.sh" "$work/unsigned.app"
# An explicit app path goes through the same verifier before activation. No
# registration, replacement, re-signing or metadata changes should occur.
reject "$work/activation.log" bash "$SCRIPT_DIR/activate.sh" "$work/unsigned.app"
# Test ZIP activation target selection without touching /Applications or
# invoking LaunchServices, Finder, or any other real registration step. Only
# paths inside the temp fixture can be verified or copied. The simulated
# verifier always rejects Gatekeeper and the fixture cannot reach OS commands.
fixture="$work/release-fixture"
mkdir -p "$fixture/CloudDrive.app/Contents" "$fixture/install/CloudDrive.app/Contents"
export ACTIVATION_FIXTURE="$fixture"
export ACTIVATION_VERIFY_LOG="$fixture/verify.log"
python3 - "$SCRIPT_DIR/activate.sh" "$fixture" <<'PY_ACTIVATE'
from pathlib import Path
import sys
source = Path(sys.argv[1]).read_text()
fixture = Path(sys.argv[2])
assert source.count('INSTALLED_APP="/Applications/CloudDrive.app"') == 1
assert source.count('EXT_PATH="$TARGET_APP/Contents/PlugIns/CloudDriveFileProvider.appex"') == 1
source = source.replace('INSTALLED_APP="/Applications/CloudDrive.app"', 'INSTALLED_APP="$ACTIVATION_FIXTURE/install/CloudDrive.app"')
source = source.split('EXT_PATH="$TARGET_APP/Contents/PlugIns/CloudDriveFileProvider.appex"', 1)[0]
(fixture / 'activate.sh').write_text(source + '\necho "Unexpected registration attempt" >&2\nexit 99\n')
PY_ACTIVATE
cat > "$fixture/verify-app-trust.sh" <<'VERIFY_FIXTURE'
#!/bin/bash
set -eu
case "$1" in "$ACTIVATION_FIXTURE"/*) ;; *) exit 99 ;; esac
printf '%s|%s\n' "$1" "${2:---prepare}" >> "$ACTIVATION_VERIFY_LOG"
[[ "${2:---prepare}" != --require-gatekeeper ]]
VERIFY_FIXTURE
# Both verification files must be supplied, even though this test stub does
# not invoke the second one. Neither production verifier is modified.
touch "$fixture/verify-release-identity.sh"
cat > "$fixture/CloudDrive.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleShortVersionString</key><string>1.3.1</string><key>CFBundleVersion</key><string>43</string></dict></plist>
PLIST
cp "$fixture/CloudDrive.app/Contents/Info.plist" "$fixture/install/CloudDrive.app/Contents/Info.plist"
printf 'new content' > "$fixture/CloudDrive.app/Contents/payload"
printf 'old content' > "$fixture/install/CloudDrive.app/Contents/payload"
reject "$work/mismatched-package.log" bash "$fixture/activate.sh"
grep -q 'Different CloudDrive already installed' "$work/mismatched-package.log"
grep -q 'Installed: 1.3.1 (build 43)' "$work/mismatched-package.log"
grep -q 'Candidate: 1.3.1 (build 43)' "$work/mismatched-package.log"
[[ $(cat "$fixture/install/CloudDrive.app/Contents/payload") == 'old content' ]]
[[ $(cat "$ACTIVATION_VERIFY_LOG") == "$fixture/CloudDrive.app|--prepare" ]]
# Missing identity script stops before trust or registration.
rm "$fixture/verify-release-identity.sh"
: > "$ACTIVATION_VERIFY_LOG"
reject "$work/missing-verifier.log" bash "$fixture/activate.sh"
grep -q 'Missing trust/identity verifier' "$work/missing-verifier.log"
[[ ! -s "$ACTIVATION_VERIFY_LOG" ]]
touch "$fixture/verify-release-identity.sh"
# Explicitly reactivating the existing app is distinct from upgrading it.
reject "$work/explicit-existing.log" bash "$fixture/activate.sh" "$fixture/install/CloudDrive.app"
grep -Fxq "$fixture/install/CloudDrive.app|--require-gatekeeper" "$ACTIVATION_VERIFY_LOG"
# Identical installed bytes are verified independently before Gatekeeper.
cp "$fixture/CloudDrive.app/Contents/payload" "$fixture/install/CloudDrive.app/Contents/payload"
: > "$ACTIVATION_VERIFY_LOG"
reject "$work/identical-package.log" bash "$fixture/activate.sh"
grep -Fxq "$fixture/CloudDrive.app|--prepare" "$ACTIVATION_VERIFY_LOG"
grep -Fxq "$fixture/install/CloudDrive.app|--require-gatekeeper" "$ACTIVATION_VERIFY_LOG"
# A fresh install can copy the candidate, but still must stop at Gatekeeper.
rm -rf "$fixture/install/CloudDrive.app"
: > "$ACTIVATION_VERIFY_LOG"
reject "$work/fresh-package.log" bash "$fixture/activate.sh"
[[ $(cat "$fixture/install/CloudDrive.app/Contents/payload") == 'new content' ]]
grep -Fxq "$fixture/install/CloudDrive.app|--require-gatekeeper" "$ACTIVATION_VERIFY_LOG"
# Static manifest regression: the packaged (not only copied-to-dist) list
# includes every activation dependency and the archive uses that exact list.
python3 - "$SCRIPT_DIR/package.sh" <<'PY_MANIFEST'
import re, sys
source = open(sys.argv[1]).read()
manifest = re.search(r'^RELEASE_TOP_LEVEL_ITEMS=\(([^\n]*)\)$', source, re.M)
assert manifest is not None
required = {'CloudDrive.app', 'activate.sh', 'upgrade.sh', 'verify-app-trust.sh', 'verify-development-launch.sh', 'verify-release-identity.sh', 'migrate-v0.1.1.sh', 'inspect-legacy-v0.1.1.sh'}
assert required.issubset(manifest.group(1).split()), manifest.group(1)
assert re.search(r'zip .*"\$\{RELEASE_TOP_LEVEL_ITEMS\[@\]\}"', source)
print('Archive manifest includes the activation trust scripts')
PY_MANIFEST
echo 'Activation target selection, same-version mismatch, and Gatekeeper-stop fixture checks passed'
# Test only the package preflight and bundle version verifier, never invoke
# xcodebuild or the full packaging script in this targeted regression.
version_fixture="$work/release-version-fixture"
mkdir -p "$version_fixture/build/dist"
python3 - "$SCRIPT_DIR/package.sh" "$version_fixture" <<'PY_VERSION'
from pathlib import Path
import plistlib, sys
source=Path(sys.argv[1]).read_text(); root=Path(sys.argv[2])
a=source.index('CONFIGURATION="${1:-Release}"')
b=source.index('if [ -x "/Applications/Xcode.app', a)
(root/'check.sh').write_text('#!/bin/bash\nset -e\nREPO_ROOT="$VERSION_FIXTURE"\n'+source[a:b]+'\nverify_package_versions "$VERSION_FIXTURE/candidate.app" "$REQUESTED_BUILD_NUMBER"\n')
for app,build in [(root/'candidate.app',49),(root/'build/dist/CloudDrive.app',48)]:
    for relative in ('','Contents/PlugIns/CloudDriveFileProvider.appex','Contents/PlugIns/CloudDriveQuickAction.appex'):
        path=app/relative/'Contents'; path.mkdir(parents=True,exist_ok=True)
        (path/'Info.plist').write_bytes(plistlib.dumps({'CFBundleShortVersionString':'1.3.1','CFBundleVersion':str(build)}))
PY_VERSION
export VERSION_FIXTURE="$version_fixture"
reject "$work/no-build-number.log" env -u CLOUDDRIVE_PACKAGE_BUILD_NUMBER CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION=0 bash "$version_fixture/check.sh" Release
grep -q 'Release requires CLOUDDRIVE_PACKAGE_BUILD_NUMBER' "$work/no-build-number.log"
reject "$work/old-build-number.log" env CLOUDDRIVE_PACKAGE_BUILD_NUMBER=48 CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION=0 bash "$version_fixture/check.sh" Release
grep -q 'documented signed baseline 48' "$work/old-build-number.log"
env CLOUDDRIVE_PACKAGE_BUILD_NUMBER=49 CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION=0 bash "$version_fixture/check.sh" Release
# Three-component mismatch and mismatch against requested build both reject.
/usr/libexec/PlistBuddy -c 'Set :CFBundleVersion 48' "$version_fixture/candidate.app/Contents/PlugIns/CloudDriveFileProvider.appex/Contents/Info.plist"
reject "$work/component-build-mismatch.log" env CLOUDDRIVE_PACKAGE_BUILD_NUMBER=49 CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION=0 bash "$version_fixture/check.sh" Release
grep -q 'Component version does not match' "$work/component-build-mismatch.log"
/usr/libexec/PlistBuddy -c 'Set :CFBundleVersion 49' "$version_fixture/candidate.app/Contents/PlugIns/CloudDriveFileProvider.appex/Contents/Info.plist"
reject "$work/requested-build-mismatch.log" env CLOUDDRIVE_PACKAGE_BUILD_NUMBER=50 CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION=0 bash "$version_fixture/check.sh" Release
grep -q 'does not match explicitly requested 50' "$work/requested-build-mismatch.log"
/usr/libexec/PlistBuddy -c 'Set :CFBundleVersion 50' "$version_fixture/build/dist/CloudDrive.app/Contents/Info.plist"
reject "$work/local-package-build-reuse.log" env CLOUDDRIVE_PACKAGE_BUILD_NUMBER=49 CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION=0 bash "$version_fixture/check.sh" Release
grep -q 'must exceed previous local package 50' "$work/local-package-build-reuse.log"
echo 'Explicit release build-number and component consistency fixture checks passed'

/usr/bin/plutil -lint "$ROOT/Sources/CloudDriveFileProvider/Info.plist"
python3 - "$ROOT/Sources/CloudDriveFileProvider/Info.plist" <<'PY'
# -*- coding: utf-8 -*-
import pathlib,plistlib,subprocess,sys
root=pathlib.Path(sys.argv[1]).parent
with open(sys.argv[1], 'rb') as f: p=plistlib.load(f)['NSExtension']
a={x['NSExtensionFileProviderActionIdentifier']:x['NSExtensionFileProviderActionName'] for x in p['NSExtensionFileProviderActions']}
expected={'pin':('Keep Downloaded','保留下载'),'unpin':('Stop Keeping Downloaded','取消保留下载'),'excludeFromSync':('Ignore Sync','忽略同步'),'resumeSync':('Resume Sync','恢复同步')}
for suffix,(key,zh) in expected.items():
    assert a['net.aabg.CloudDrive.action.'+suffix]==key,(suffix,a)
    for filename in ('InfoPlist.strings','Localizable.strings'):
        for lang,want in [('en',key),('zh-Hans',zh)]:
            table=plistlib.loads(subprocess.check_output(['/usr/bin/plutil','-convert','xml1','-o','-',str(root/(lang+'.lproj')/filename)]))
            assert table[key]==want,(lang,filename,key,table[key])
assert p.get('NSExtensionFileProviderAllowsContextualMenuDownloadEntry', True) is True
print('Finder: native Download Now preserved; stable retain and sync exclusion/resume action names and localized labels verified')
PY
reject "$work/identity-missing.log" bash "$SCRIPT_DIR/verify-release-identity.sh" "$work/missing.app"
reject "$work/identity-unsigned.log" bash "$SCRIPT_DIR/verify-release-identity.sh" "$work/unsigned.app"
if [[ $# -gt 0 ]]; then
    # A revoked build may still have the exact old identity. Verify this
    # independently, then show the trust gate separately rejects execution.
    bash "$SCRIPT_DIR/verify-release-identity.sh" "$1"
    reject "$work/wrong-identity.log" bash "$SCRIPT_DIR/verify-release-identity.sh" "$1/Contents/PlugIns/CloudDriveQuickAction.appex"
    grep -q 'Bundle identifier or Team changed' "$work/wrong-identity.log"
    reject "$work/revoked.log" bash "$SCRIPT_DIR/verify-app-trust.sh" "$1"
    grep -q 'CERT_REVOKED' "$work/revoked.log"
    reject "$work/revoked-activation.log" bash "$SCRIPT_DIR/activate.sh" "$1"
    grep -q 'CERT_REVOKED' "$work/revoked-activation.log"
    echo 'Actual revoked application rejected at the verify and activation entry points'
fi
echo 'Install trust and Finder menu targeted checks passed'
