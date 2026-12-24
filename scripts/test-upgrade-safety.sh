#!/bin/bash
# Integration of the public activate.sh --upgrade entry with synthetic bundles.
# All OS/process/registry commands which could touch real state are redirected
# into an isolated fixture; the signed App/CLI checks are mocked, not claimed.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT=$(mktemp -d)
ROOT=$(cd "$ROOT" && pwd -P)
trap 'rm -rf "$ROOT"' EXIT
for file in upgrade.sh activate.sh package.sh; do bash -n "$SCRIPT_DIR/$file"; done
create_fixture() {
    local scenario=$1
    export FIXTURE="$ROOT/$scenario.$RANDOM"
    export UPGRADE_SCENARIO="$scenario"
    mkdir -p "$FIXTURE/install" "$FIXTURE/package" "$FIXTURE/mock"
    python3 - "$SCRIPT_DIR" "$FIXTURE" "$scenario" <<'PY'
from pathlib import Path
import plistlib,sys
src,root,scenario=Path(sys.argv[1]),Path(sys.argv[2]),sys.argv[3]
package=root/'package'; install=root/'install'
upgrade=(src/'upgrade.sh').read_text()
for old,new in {
 'INSTALLED_APP="/Applications/CloudDrive.app"':'INSTALLED_APP="$FIXTURE/install/CloudDrive.app"',
 'INSTALL_DIR="/Applications"':'INSTALL_DIR="$FIXTURE/install"',
 '/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister':'"$FIXTURE/mock/lsregister"',
 '/usr/bin/pluginkit':'"$FIXTURE/mock/pluginkit"',
 '/usr/bin/open':'"$FIXTURE/mock/open"',
 '/usr/bin/codesign':'"$FIXTURE/mock/codesign"',
 '/usr/bin/lipo':'"$FIXTURE/mock/lipo"',
 '/usr/sbin/lsof':'"$FIXTURE/mock/lsof"',
 '/usr/bin/sw_vers':'"$FIXTURE/mock/sw_vers"',
 '/bin/ps':'"$FIXTURE/mock/ps"',
 '/bin/kill -TERM':'"$FIXTURE/mock/kill" -TERM',
 '/bin/kill -KILL':'"$FIXTURE/mock/kill" -KILL',
 '/bin/sleep':'"$FIXTURE/mock/sleep"',
}.items():
    assert old in upgrade, old
    upgrade=upgrade.replace(old,new)
(package/'upgrade.sh').write_text(upgrade)
# Only retain the upgrade dispatch and abort if any other activation branch is reached.
activate=(src/'activate.sh').read_text(); delimiter='# Explicit paths are intentional.'
assert delimiter in activate and 'exec bash "$SCRIPT_DIR/upgrade.sh"' in activate.split(delimiter)[0]
(package/'activate.sh').write_text(activate.split(delimiter,1)[0]+'\nexit 99\n')
for app,build in [(install/'CloudDrive.app',34),(package/'CloudDrive.app',34 if scenario=='equal-build' else 35)]:
    for sub,id,name in [('', 'net.aabg.CloudDrive','CloudDrive'),('Contents/PlugIns/CloudDriveFileProvider.appex','net.aabg.CloudDrive.CloudDriveFileProvider','CloudDriveFileProvider'),('Contents/PlugIns/CloudDriveQuickAction.appex','net.aabg.CloudDrive.QuickAction','CloudDriveQuickAction')]:
        part=app/sub/'Contents'; (part/'MacOS').mkdir(parents=True)
        data={'CFBundleIdentifier':id,'CFBundleExecutable':name,'CFBundleShortVersionString':'1.3.1','CFBundleVersion':str(build),'LSMinimumSystemVersion':'15.1'}
        if scenario!='legacy' or app.parent==package: data['CloudDriveUpgradeProtocolVersion']=1
        if sub: data['NSExtension']={'menu': 'updated' if scenario=='menu-refresh' and app.parent==package else 'same'}
        if scenario=='component-mismatch' and app.parent==package and name=='CloudDriveFileProvider':data['CFBundleVersion']='99'
        if scenario=='system-too-old' and app.parent==package:data['LSMinimumSystemVersion']='999.0'
        (part/'Info.plist').write_bytes(plistlib.dumps(data))
        exe=part/'MacOS'/name
        exe.write_text('#!/bin/bash\nexec "$FIXTURE/mock/cli" "$0" "$@"\n'); exe.chmod(0o755)
PY
    cat > "$FIXTURE/package/verify-app-trust.sh" <<'TRUST'
#!/bin/bash
set -eu
case "$1" in "$FIXTURE"/*) ;; *) exit 99;; esac
[[ -d "$1" ]]
echo "verify|$1|${2:---prepare}" >> "$FIXTURE/events"
if [[ "$UPGRADE_SCENARIO" == gatekeeper && "$1" == "$FIXTURE/package/CloudDrive.app" ]]; then exit 1; fi
if [[ "$UPGRADE_SCENARIO" == development-* && "${2:-}" == --require-gatekeeper ]]; then exit 1; fi
if [[ -n ${CLOUDDRIVE_SIGNING_CONTINUITY_DIR:-} ]]; then [[ -s "$CLOUDDRIVE_SIGNING_CONTINUITY_DIR/CloudDrive.app.requirement" ]]; fi
TRUST
    touch "$FIXTURE/package/verify-release-identity.sh"
    cat > "$FIXTURE/package/verify-development-launch.sh" <<'DEVPROOF'
development_launch_proof() {
    local build
    build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$1/Contents/Info.plist")
    echo "probe|$build" >> "$FIXTURE/events"
    [[ "$UPGRADE_SCENARIO" != development-refused || "$build" != 35 ]] || fail 'Normal launch rejected (fixture)'
    DEVELOPMENT_PROOF=$(stat -f '%d:%i' "$1/Contents/MacOS/CloudDrive")
}
trusted_after_launch() {
    [[ -n "$2" && "$2" == "$(stat -f '%d:%i' "$1/Contents/MacOS/CloudDrive")" ]]
}
DEVPROOF
    cat > "$FIXTURE/mock/cli" <<'CLI'
#!/bin/bash
set -eu
exe=$1; shift; app=$(dirname "$(dirname "$(dirname "$exe")")")
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist")
echo "cli|$build|$*" >> "$FIXTURE/events"
case "$1" in
 --upgrade-preflight)
   [[ "$UPGRADE_SCENARIO" != pending ]] || exit 1
   echo CLOUDDRIVE_UPGRADE_PREFLIGHT_OK;;
 --upgrade-health-check)
   [[ "$UPGRADE_SCENARIO" != bad-health || "$build" != 35 ]] || exit 1
   echo CLOUDDRIVE_UPGRADE_HEALTH_OK;;
 --upgrade-domain-snapshot)
   if [[ "$UPGRADE_SCENARIO" == domain-changed && "$build" == 35 ]]; then digest=$(printf '%064d' 2)
   else digest=$(printf '%064d' 1); fi
   echo "CLOUDDRIVE_UPGRADE_DOMAINS_SHA256=$digest";;
 --upgrade-acquire)
   [[ ! -e "$FIXTURE/marker" ]]; printf '%s %s\n' "$2" "$3" > "$FIXTURE/marker"
   echo CLOUDDRIVE_UPGRADE_ACQUIRE_OK;;
 --upgrade-release)
   [[ "$(cat "$FIXTURE/marker")" == "$2 $3" ]]; rm "$FIXTURE/marker"
   echo CLOUDDRIVE_UPGRADE_RELEASE_OK;;
 --upgrade-recover)
   [[ -f "$FIXTURE/marker" ]]; rm "$FIXTURE/marker"; echo CLOUDDRIVE_UPGRADE_RECOVER_OK;;
 *) exit 99;;
esac
CLI
    cat > "$FIXTURE/mock/pluginkit" <<'PLUGIN'
#!/bin/bash
set -eu
if [[ "$1" != -m ]]; then echo "registration|$*" >> "$FIXTURE/events"; exit 0; fi
id=${!#}
case "$id" in
 net.aabg.CloudDrive.CloudDriveFileProvider) component=CloudDriveFileProvider.appex;;
 net.aabg.CloudDrive.QuickAction) component=CloudDriveQuickAction.appex;;
 *) exit 99;;
esac
app="$FIXTURE/install/CloudDrive.app"
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist")
path="$app/Contents/PlugIns/$component"
if [[ "$UPGRADE_SCENARIO" == stale-plugin && "$build" == 35 ]]; then path="$FIXTURE/unexpected/$component"; fi
if [[ "$UPGRADE_SCENARIO" == retry-plugin && "$build" == 35 && ! -f "$FIXTURE/retried" ]]; then
  touch "$FIXTURE/retried"; path="$FIXTURE/unexpected/$component"
fi
printf '+    %s(1.3.1)\tUUID\tDATE\t%s\n (1 plug-in)\n' "$id" "$path"
PLUGIN
    cat > "$FIXTURE/mock/ps" <<'PS'
#!/bin/bash
set -eu
case "$*" in
 *uid=,pid=,comm=*) if [[ "$UPGRADE_SCENARIO" == menu-refresh ]]; then
    if [[ -f "$FIXTURE/finder-restarted" ]]; then pid=90002; else pid=90001; fi
    printf '%s %s /System/Library/CoreServices/Finder.app/Contents/MacOS/Finder\n' "$(id -u)" "$pid"
 fi
 if [[ -f "$FIXTURE/main-started" ]]; then printf '%s 90003 %s/install/CloudDrive.app/Contents/MacOS/CloudDrive\n' "$(id -u)" "$FIXTURE"; fi
 if [[ "$UPGRADE_SCENARIO" == foreign-process ]]; then printf '%s 90004 %s/other/CloudDrive.app/Contents/MacOS/CloudDrive\n' "$(id -u)" "$FIXTURE"; fi
 if [[ "$UPGRADE_SCENARIO" == other-user-shared ]]; then printf '9999 90005 %s/install/CloudDrive.app/Contents/MacOS/CloudDrive\n' "$FIXTURE"; fi
 if [[ "$UPGRADE_SCENARIO" == other-user-private ]]; then printf '9999 90005 %s/other/CloudDrive.app/Contents/MacOS/CloudDrive\n' "$FIXTURE"; fi
 exit 0;;
 -p*) exit 1;;
esac
if [[ -f "$FIXTURE/main-started" ]]; then printf '90003 %s/install/CloudDrive.app/Contents/MacOS/CloudDrive\n' "$FIXTURE"; fi
if [[ "$UPGRADE_SCENARIO" == foreign-process ]]; then printf '90004 %s/other/CloudDrive.app/Contents/MacOS/CloudDrive\n' "$FIXTURE"; fi
PS
    cat > "$FIXTURE/mock/lsof" <<'LSOF'
#!/bin/bash
set -eu
exe="$FIXTURE/install/CloudDrive.app/Contents/MacOS/CloudDrive"
node=$(stat -f '%i' "$exe"); dev=$(stat -f '%d' "$exe")
if [[ "$UPGRADE_SCENARIO" == wrong-loaded-image ]]; then node=123; fi
printf 'ftxt\nD0x%x\ni%s\nn%s\n' "$dev" "$node" "$exe"
LSOF
    cat > "$FIXTURE/mock/open" <<'OPEN'
#!/bin/bash
set -eu
[[ "$2" == "$FIXTURE/install/CloudDrive.app" ]]
echo 'open|main' >> "$FIXTURE/events"
[[ "$UPGRADE_SCENARIO" != launch-fail ]] || exit 1
touch "$FIXTURE/main-started"
OPEN
    cat > "$FIXTURE/mock/kill" <<'KILL'
#!/bin/bash
set -eu
if [[ "$1" == -TERM && "$2" == 90001 ]]; then touch "$FIXTURE/finder-restarted"; exit 0; fi
# Never signal any unrelated or real process in a test.
exit 99
KILL
    for name in lsregister lipo; do printf '#!/bin/bash\nexit 0\n' > "$FIXTURE/mock/$name"; done
    cat > "$FIXTURE/mock/codesign" <<'CODESIGN'
#!/bin/bash
if [[ "$*" == *-dv* && "$UPGRADE_SCENARIO" == development-* ]]; then
    echo 'Authority=Apple Development: Fixture' >&2
else
    echo 'designated => identifier fixture' >&2
fi
CODESIGN
    printf '#!/bin/bash\necho 27.2.1\n' > "$FIXTURE/mock/sw_vers"
    printf '#!/bin/bash\n/bin/sleep 0.05\n' > "$FIXTURE/mock/sleep"
    chmod +x "$FIXTURE/mock/"*
}
run_case() {
    local case_name=$1 expected_result=$2 expected_build=$3; shift 3
    create_fixture "$case_name"
    local status=0 out="$FIXTURE/result"
    printf 'UPGRADE\n' | bash "$FIXTURE/package/activate.sh" --upgrade "$@" > "$out" 2>&1 || status=$?
    if [[ "$expected_result" == success ]]; then [[ $status == 0 ]] || { cat "$out"; exit 1; }; else [[ $status != 0 ]] || { cat "$out"; exit 1; }; fi
    actual=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$FIXTURE/install/CloudDrive.app/Contents/Info.plist")
    [[ "$actual" == "$expected_build" ]] || { cat "$out"; echo "$case_name: expected build $expected_build, actual $actual"; exit 1; }
    [[ ! -e "$FIXTURE/marker" && ! -e "$FIXTURE/install/.CloudDrive-upgrade-lock" ]] || { cat "$out"; echo "$case_name: leaked marker or shell lock"; exit 1; }
    echo "PASS $case_name: exit=$status, installed build=$actual"
}
run_case success success 35
grep -q 'Upgrade complete' "$FIXTURE/result"
find "$FIXTURE/install" -name previous-app.backup -type d | grep -q .
run_case legacy failure 34
grep -q 'lacks the maintenance-lock protocol' "$FIXTURE/result"
run_case equal-build failure 34
grep -q 'Refusing equal/reused build or downgrade' "$FIXTURE/result"
run_case pending failure 34
! grep -q '|--upgrade-acquire' "$FIXTURE/events"
run_case gatekeeper failure 34
! grep -q '|--upgrade-acquire' "$FIXTURE/events"
run_case component-mismatch failure 34
run_case system-too-old failure 34
run_case foreign-process failure 34
run_case other-user-shared failure 34
run_case other-user-private success 35
run_case development-success success 35
grep -q '^probe|34$' "$FIXTURE/events"
grep -q '^probe|35$' "$FIXTURE/events"
python3 - "$FIXTURE/events" <<'ORDER'
import sys
events=open(sys.argv[1]).read().splitlines()
assert events.index('probe|34') < next(i for i,x in enumerate(events) if 'cli|34|--upgrade-acquire' in x)
assert events.index('probe|35') < next(i for i,x in enumerate(events) if 'cli|35|--upgrade-health-check' in x)
ORDER
run_case development-refused failure 34
grep -q 'previous signed application restored' "$FIXTURE/result"
run_case bad-health failure 34
grep -q 'previous signed application restored' "$FIXTURE/result"
find "$FIXTURE/install" -name failed-app.backup -type d | grep -q .
run_case domain-changed failure 34
grep -q 'domain identities changed before release' "$FIXTURE/result"
run_case stale-plugin failure 34
grep -q 'previous signed application restored' "$FIXTURE/result"
run_case retry-plugin success 35
grep -q 'selection is stale; refreshing' "$FIXTURE/result"
run_case launch-fail failure 35
grep -q 'Post-release failure' "$FIXTURE/result"
find "$FIXTURE/install" -name previous-app.backup -type d | grep -q .
run_case wrong-loaded-image failure 35
grep -q 'Stale or unprovable process image' "$FIXTURE/result"
run_case menu-refresh success 35
[[ -f "$FIXTURE/finder-restarted" ]]
run_case menu-refresh success 35 --no-finder-refresh 2>/dev/null || exit 1
[[ ! -e "$FIXTURE/finder-restarted" ]]

create_fixture recover
mkdir "$FIXTURE/install/.CloudDrive-upgrade-lock"
printf 'pid=90099\n' > "$FIXTURE/install/.CloudDrive-upgrade-lock/owner"
printf 'abandoned-token 90099\n' > "$FIXTURE/marker"
printf 'RECOVER\n' | bash "$FIXTURE/package/activate.sh" --upgrade --recover > "$FIXTURE/result" 2>&1 || { cat "$FIXTURE/result"; exit 1; }
[[ ! -e "$FIXTURE/marker" && ! -e "$FIXTURE/install/.CloudDrive-upgrade-lock" ]]
grep -q 'Abandoned upgrade marker recovered' "$FIXTURE/result"
echo 'PASS explicit recovery of a dead-owner marker (fixture)'
