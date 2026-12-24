#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d /tmp/clouddrive-namespace-policy.XXXXXX)"
trap 'rm -rf "$tmp"' EXIT
source="Sources/CloudDriveContracts/Sync/FileSlotTimelineFeature.swift"
probe="Tests/Fixtures/NamespaceAdmissionPolicyProbe.swift"
trash="Sources/CloudDriveContracts/Sync/VaultTrashFeature.swift"
swiftc "$source" "$trash" "$probe" -O -o "$tmp/CloudDrive"
swiftc "$source" "$trash" "$probe" -O -D CLOUDDRIVE_LIVE_FIXTURE_ADMISSION -o "$tmp/CloudDrivePreview"
swiftc "$source" "$trash" "$probe" -D DEBUG -o "$tmp/CloudDriveTestsRunner"
swiftc "$source" "$trash" "$probe" -O -D CLOUDDRIVE_PRODUCTION_VAULT_TRASH -o "$tmp/CloudDriveProductionCandidate"
env CLOUDDRIVE_BUILD_PRODUCTION_VAULT_TRASH=0 "$tmp/CloudDriveProductionCandidate" --production-release
env CLOUDDRIVE_BUILD_PRODUCTION_VAULT_TRASH=1 CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION=1 CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=1 CLOUDDRIVE_TEST_DIRECTORY_MOVE=1 "$tmp/CloudDrive"
env CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION=0 CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=0 CLOUDDRIVE_TEST_DIRECTORY_MOVE=0 "$tmp/CloudDrivePreview" --fixture-release
env CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION=1 CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=1 CLOUDDRIVE_TEST_DIRECTORY_MOVE=1 "$tmp/CloudDrivePreview" --fixture-release
env CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION=0 CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=0 CLOUDDRIVE_TEST_DIRECTORY_MOVE=0 "$tmp/CloudDriveTestsRunner"
env CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=1 CLOUDDRIVE_TEST_DIRECTORY_MOVE=0 "$tmp/CloudDriveTestsRunner" --debug-file
env CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=1 CLOUDDRIVE_TEST_DIRECTORY_MOVE=1 "$tmp/CloudDriveTestsRunner" --debug-file --debug-directory
# Confirm manifest condition applies only to Release Contracts compilation.
env CLOUDDRIVE_BUILD_PRODUCTION_VAULT_TRASH=0 CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION=0 swift package dump-package > "$tmp/off.json"
env CLOUDDRIVE_BUILD_PRODUCTION_VAULT_TRASH=0 CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION=1 swift package dump-package > "$tmp/on.json"
env CLOUDDRIVE_BUILD_PRODUCTION_VAULT_TRASH=1 CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION=0 swift package dump-package > "$tmp/production.json"
env -u CLOUDDRIVE_BUILD_PRODUCTION_VAULT_TRASH -u CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION swift package dump-package > "$tmp/default.json"
env CLOUDDRIVE_BUILD_PRODUCTION_VAULT_TRASH=1 CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION=1 swift package dump-package > "$tmp/conflict.json"
python3 - "$tmp/off.json" "$tmp/on.json" "$tmp/production.json" "$tmp/default.json" "$tmp/conflict.json" <<'PY'
import json,sys
a,b,c,d,e=(json.load(open(x)) for x in sys.argv[1:])
def settings(manifest):
    return next(t for t in manifest["targets"] if t["name"]=="CloudDriveContracts")["settings"]
assert not settings(a), settings(a)
s = settings(b)
assert len(s)==1 and s[0]["condition"]["config"]=="release" and s[0]["kind"]["define"]["_0"]=="CLOUDDRIVE_LIVE_FIXTURE_ADMISSION", s
p=settings(c)
assert len(p)==1 and p[0]["condition"]["config"]=="release" and p[0]["kind"]["define"]["_0"]=="CLOUDDRIVE_PRODUCTION_VAULT_TRASH", p
assert settings(d)==p, settings(d)
assert settings(e)==s, settings(e)
print("NAMESPACE ADMISSION MANIFEST PASS ordinary Release default; preview isolated; explicit off")
PY
