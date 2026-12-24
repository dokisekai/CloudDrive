#!/bin/bash
set -e

# ==============================================================================
# CloudDrive Release 打包发布脚本 / Release Packaging Script
# ==============================================================================
# 生成适用于免 Xcode 分发给其他用户的免安包 (包含 CloudDrive.app, activate.sh, README.txt)
# Generates release zip with CloudDrive.app, activate.sh, and bilingual README.txt
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

echo "=================================================="
echo "📦 开始打包 CloudDrive 免 Xcode 分发包"
echo "   Packaging CloudDrive Distribution Archive..."
echo "=================================================="

# 1. 确保已运行编译或直接编译 Release 产物
CONFIGURATION="${1:-Release}"

# Release build numbers must be explicit and strictly increase. The documented
# signed acceptance baseline reached build 48 (README and acceptance docs).
# Maintainers must also compare the latest publicly distributed build, which a
# checkout alone cannot establish. Do not silently fall back to Xcode's Run
# build number or invent a timestamp. An isolated fixture isn't a release.
KNOWN_RELEASE_BUILD_FLOOR=48
REQUESTED_BUILD_NUMBER="${CLOUDDRIVE_PACKAGE_BUILD_NUMBER:-}"
if [ "$CONFIGURATION" = Release ] && [ "${CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION:-0}" != 1 ]; then
    if [[ ! "$REQUESTED_BUILD_NUMBER" =~ ^[1-9][0-9]{0,8}$ ]]; then
        echo "正式 Release 必须显式指定 CLOUDDRIVE_PACKAGE_BUILD_NUMBER 为递增正整数，且大于最新已发布编号。" >&2
        echo "Release requires CLOUDDRIVE_PACKAGE_BUILD_NUMBER greater than the latest distributed build; local Xcode Run defaults are not release numbers." >&2
        exit 1
    fi
    if (( 10#$REQUESTED_BUILD_NUMBER <= KNOWN_RELEASE_BUILD_FLOOR )); then
        echo "Release build number must exceed documented signed baseline $KNOWN_RELEASE_BUILD_FLOOR." >&2
        exit 1
    fi
    if [ -d "$REPO_ROOT/build/dist/CloudDrive.app" ]; then
        prior=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$REPO_ROOT/build/dist/CloudDrive.app/Contents/Info.plist" 2>/dev/null) || {
            echo "Previous package build number unavailable; resolve the existing release artifact before packaging." >&2; exit 1;
        }
        [[ "$prior" =~ ^[1-9][0-9]{0,8}$ ]] || { echo "Previous package build number is invalid; resolve the existing release artifact." >&2; exit 1; }
        if (( 10#$REQUESTED_BUILD_NUMBER <= 10#$prior )); then
            echo "Release build number must exceed previous local package $prior; specify a fresh build number." >&2
            exit 1
        fi
    fi
fi
if [[ -n "$REQUESTED_BUILD_NUMBER" && ! "$REQUESTED_BUILD_NUMBER" =~ ^[1-9][0-9]{0,8}$ ]]; then
    echo "Invalid explicit build number (expected a positive integer)." >&2
    exit 1
fi

verify_package_versions() {
    local app=$1 expected=$2 short build part part_short part_build
    short=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist") || return 1
    build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist") || return 1
    [[ "$short" =~ ^[0-9]+(\.[0-9]+){0,2}$ && "$build" =~ ^[1-9][0-9]{0,8}$ ]] || { echo "Invalid built version metadata" >&2; return 1; }
    if [[ -n "$expected" && "$build" != "$expected" ]]; then
        echo "Built application build $build does not match explicitly requested $expected." >&2; return 1
    fi
    for part in "$app/Contents/PlugIns/CloudDriveFileProvider.appex" "$app/Contents/PlugIns/CloudDriveQuickAction.appex"; do
        part_short=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$part/Contents/Info.plist") || return 1
        part_build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$part/Contents/Info.plist") || return 1
        if [[ "$part_short" != "$short" || "$part_build" != "$build" ]]; then
            echo "Component version does not match main app: $(basename "$part")" >&2; return 1
        fi
    done
    printf 'All three application components verified: version %s, build %s\n' "$short" "$build"
}


if [ -x "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild" ]; then
    XCODEBUILD="/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild"
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
elif command -v xcodebuild >/dev/null 2>&1; then
    XCODEBUILD="xcodebuild"
else
    echo "❌ 未找到 xcodebuild，打包需要 Xcode 环境。"
    echo "   xcodebuild not found. Full Xcode is required to build packages."
    exit 1
fi

echo "🔨 正在构建 Universal 通用二进制 (${CONFIGURATION} 配置，支持 Apple Silicon arm64 + Intel x86_64)..."
echo "   Building Universal Binary (${CONFIGURATION}, arm64 + x86_64)..."
BUILD_LOG="${CLOUDDRIVE_PACKAGE_BUILD_LOG:-$(mktemp /tmp/clouddrive_pkg_build.XXXXXX)}"
DERIVED_ARGS=()
if [ -n "${CLOUDDRIVE_PACKAGE_DERIVED_DATA:-}" ]; then
    DERIVED_ARGS=(-derivedDataPath "$CLOUDDRIVE_PACKAGE_DERIVED_DATA")
fi
if [ "${CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION:-0}" = 1 ]; then
    if [ "$CONFIGURATION" != Release ] || [ -z "${CLOUDDRIVE_PACKAGE_DERIVED_DATA:-}" ] || [ -z "${CLOUDDRIVE_PACKAGE_BUILD_LOG:-}" ]; then
        echo "Fixture-only package requires Release, isolated DerivedData and retained compiler log." >&2
        exit 1
    fi
fi
VERSION_ARGS=()
if [ -n "$REQUESTED_BUILD_NUMBER" ]; then
    VERSION_ARGS=("CURRENT_PROJECT_VERSION=$REQUESTED_BUILD_NUMBER")
fi
ADMISSION_ARGS=()
FIXTURE_ADMISSION="${CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION:-0}"
PRODUCTION_ADMISSION="${CLOUDDRIVE_BUILD_PRODUCTION_VAULT_TRASH:-1}"
case "$PRODUCTION_ADMISSION" in 0|1) ;; *) echo "Invalid production admission value" >&2; exit 1;; esac
if [ "$FIXTURE_ADMISSION" = 1 ]; then
    # Preview never includes the production definition even if a manifest cache
    # is stale. Require a fresh compiler proof for the actual package.
    if [ "${CLOUDDRIVE_BUILD_PRODUCTION_VAULT_TRASH:-0}" = 1 ]; then
        echo "Fixture and production admission cannot be combined." >&2
        exit 1
    fi
    PRODUCTION_ADMISSION=0
    ADMISSION_ARGS=('SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) CLOUDDRIVE_LIVE_FIXTURE_ADMISSION')
elif [ "$CONFIGURATION" = Release ] && [ "$PRODUCTION_ADMISSION" = 1 ]; then
    ADMISSION_ARGS=('SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) CLOUDDRIVE_PRODUCTION_VAULT_TRASH')
else
    PRODUCTION_ADMISSION=0
fi
export CLOUDDRIVE_BUILD_PRODUCTION_VAULT_TRASH="$PRODUCTION_ADMISSION"
CD_NFS_UNIVERSAL=1 "$REPO_ROOT/scripts/build-direct-nfs-bridge.sh"
CD_SMB_UNIVERSAL=1 "$REPO_ROOT/scripts/build-direct-smb-bridge.sh"
NFS_NATIVE="$REPO_ROOT/.build/native-nfs-universal"
SMB_NATIVE="$REPO_ROOT/.build/native-smb-universal"
if ! "$XCODEBUILD" -scheme CloudDrive -configuration "$CONFIGURATION" "${DERIVED_ARGS[@]}" build ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO CLOUDDRIVE_OAUTH_PROFILE=production CLOUDDRIVE_NATIVE_NFS_DIR="$NFS_NATIVE" CLOUDDRIVE_NATIVE_SMB_DIR="$SMB_NATIVE" "${VERSION_ARGS[@]}" "${ADMISSION_ARGS[@]}" > "$BUILD_LOG" 2>&1; then
    echo "❌ 编译失败 / Build failed. Log tail:"
    tail -n 20 "$BUILD_LOG"
    exit 1
fi
fixture_condition='(-D[[:space:]]+CLOUDDRIVE_LIVE_FIXTURE_ADMISSION|-DCLOUDDRIVE_LIVE_FIXTURE_ADMISSION)'
production_condition='(-D[[:space:]]+CLOUDDRIVE_PRODUCTION_VAULT_TRASH|-DCLOUDDRIVE_PRODUCTION_VAULT_TRASH)'
if [ "$FIXTURE_ADMISSION" = 1 ]; then
    if ! grep -E "$fixture_condition" "$BUILD_LOG" >/dev/null || grep -E "$production_condition" "$BUILD_LOG" >/dev/null; then
        echo "Fixture compiler proof missing or contaminated by production; refusing package." >&2
        exit 1
    fi
elif [ "$PRODUCTION_ADMISSION" = 1 ]; then
    if ! grep -E "$production_condition" "$BUILD_LOG" >/dev/null || grep -E "$fixture_condition" "$BUILD_LOG" >/dev/null; then
        echo "Production compiler proof missing or contaminated by fixture; refusing package." >&2
        exit 1
    fi
elif grep -E "$production_condition|$fixture_condition" "$BUILD_LOG" >/dev/null; then
    echo "Unexpected admission definition; refusing package." >&2
    exit 1
fi
if [ -z "${CLOUDDRIVE_PACKAGE_BUILD_LOG:-}" ]; then rm -f "$BUILD_LOG"; fi

# 2. 定位构建产物
BUILD_PRODUCTS_DIR=$("$XCODEBUILD" -scheme CloudDrive -configuration "$CONFIGURATION" "${DERIVED_ARGS[@]}" -showBuildSettings 2>/dev/null | grep -m 1 "TARGET_BUILD_DIR =" | awk '{print $3}')
if [ -z "$BUILD_PRODUCTS_DIR" ] || [ ! -d "$BUILD_PRODUCTS_DIR/CloudDrive.app" ]; then
    if [ -n "${CLOUDDRIVE_PACKAGE_DERIVED_DATA:-}" ]; then
        echo "Isolated build product missing; refusing fallback." >&2
        exit 1
    fi
    BUILD_PRODUCTS_DIR=$(find "$HOME/Library/Developer/Xcode/DerivedData" -name "CloudDrive.app" -type d -path "*/Build/Products/${CONFIGURATION}/*" 2>/dev/null | head -n 1 | xargs dirname)
fi

APP_PATH="$BUILD_PRODUCTS_DIR/CloudDrive.app"
if [ ! -d "$APP_PATH" ]; then
    echo "❌ 未找到构建产物 / App binary not found: $APP_PATH"
    exit 1
fi

verify_package_versions "$APP_PATH" "$REQUESTED_BUILD_NUMBER" || { echo "Built bundle versions could not be verified; refusing package." >&2; exit 1; }

DIST_DIR="$REPO_ROOT/build/dist"
if [ "${CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION:-0}" = 1 ]; then
    DIST_DIR="$REPO_ROOT/build/dist-fixture-admission"
fi
rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"

echo "📂 正在整理打包目录 / Organizing distribution directory..."
cp -R "$APP_PATH" "$DIST_DIR/"
# Never include qualification registrations/credentials in a distributed app.
OAUTH_BUNDLE_CONFIG="$DIST_DIR/CloudDrive.app/Contents/Resources/CloudOAuthConfiguration.plist"
/usr/bin/python3 - "$OAUTH_BUNDLE_CONFIG" <<'PYVERIFY'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    config=plistlib.load(f)
if config.get("formatVersion") != 1 or config.get("profile") != "production":
    raise SystemExit("Refusing package with non-production OAuth registration profile")
print("Production OAuth profile verified (no credentials logged)")
PYVERIFY

# Build the pinned LGPL libnfs dependency for both supported app architectures.
# The native libraries are inside the signed app, not Homebrew or a user-supplied path.
NFS_FRAMEWORKS="$DIST_DIR/CloudDrive.app/Contents/Frameworks"
mkdir -p "$NFS_FRAMEWORKS" "$DIST_DIR/CloudDrive.app/Contents/Resources/ThirdPartyNotices"
CRYPTOLIB_CHECKOUT="$(cd "$BUILD_PRODUCTS_DIR/../../.." && pwd -P)/SourcePackages/checkouts/cryptolib-swift"
bash "$SCRIPT_DIR/verify-cryptolib-version.sh" "$CRYPTOLIB_CHECKOUT"
cp "$CRYPTOLIB_CHECKOUT/LICENSE.txt" "$DIST_DIR/CloudDrive.app/Contents/Resources/ThirdPartyNotices/CryptoLib-AGPL-3.0.txt"
SDK_CHECKOUTS="$(dirname "$CRYPTOLIB_CHECKOUT")"
for sdk in SwiftyDropbox google-api-objectivec-client-for-rest gtm-session-fetcher microsoft-authentication-library-for-objc; do
    test -f "$SDK_CHECKOUTS/$sdk/LICENSE" || { echo "Missing SDK license: $sdk" >&2; exit 1; }
    cp "$SDK_CHECKOUTS/$sdk/LICENSE" "$DIST_DIR/CloudDrive.app/Contents/Resources/ThirdPartyNotices/$sdk-LICENSE.txt"
done

printf '%s\n' 'Cryptomator CryptoLib 3.1.0; official source: https://github.com/cryptomator/cryptolib-swift/tree/70fe9a0e6de59934998a538557f8ec680a2590bb; AGPLv3 or separate commercial license. Corresponding-source obligations apply to distribution.' > "$DIST_DIR/CloudDrive.app/Contents/Resources/ThirdPartyNotices/CryptoLib-SOURCE.txt"

for lib in libCloudDriveNFS.dylib libnfs.18.dylib; do
  archs=$(lipo -archs "$NFS_NATIVE/$lib")
  [[ " $archs " == *" arm64 "* && " $archs " == *" x86_64 "* ]] || { echo "Missing architecture: $lib ($archs)" >&2; exit 1; }
  cp "$NFS_NATIVE/$lib" "$NFS_FRAMEWORKS/$lib"
done
cp "$NFS_NATIVE/libnfs-COPYING" "$DIST_DIR/CloudDrive.app/Contents/Resources/ThirdPartyNotices/libnfs-COPYING"
for lib in libCloudDriveSMB.dylib libsmb2.7.dylib; do
  archs=$(lipo -archs "$SMB_NATIVE/$lib")
  [[ " $archs " == *" arm64 "* && " $archs " == *" x86_64 "* ]] || { echo "Missing architecture: $lib ($archs)" >&2; exit 1; }
  cp "$SMB_NATIVE/$lib" "$NFS_FRAMEWORKS/$lib"
done
cp "$SMB_NATIVE/libsmb2-COPYING" "$DIST_DIR/CloudDrive.app/Contents/Resources/ThirdPartyNotices/libsmb2-COPYING"
cp "$REPO_ROOT/.build/standard-protocol-deps/libsmb2-7.0.0.tar.gz" "$DIST_DIR/CloudDrive.app/Contents/Resources/ThirdPartyNotices/"
cp "$REPO_ROOT/.build/standard-protocol-deps/libnfs-8.1.0.tar.gz" "$DIST_DIR/CloudDrive.app/Contents/Resources/ThirdPartyNotices/"
cp "$REPO_ROOT/Native/SMB/patch-libsmb2.py" "$DIST_DIR/CloudDrive.app/Contents/Resources/ThirdPartyNotices/"
cp "$REPO_ROOT/Native/NFS/patch-libnfs.py" "$DIST_DIR/CloudDrive.app/Contents/Resources/ThirdPartyNotices/"
printf '%s\n' 'libsmb2 7.0.0 (LGPL-2.1); official archive and CloudDrive native replacement/no-follow patch included.' > "$DIST_DIR/CloudDrive.app/Contents/Resources/ThirdPartyNotices/libsmb2-SOURCE.txt"

printf '%s
' 'libnfs 8.1.0, LGPL-2.1-or-later; source: https://github.com/sahlberg/libnfs/releases/tag/libnfs-8.1.0' > "$DIST_DIR/CloudDrive.app/Contents/Resources/ThirdPartyNotices/libnfs-SOURCE.txt"

mkdir -p "$DIST_DIR/CloudDrive.app/Contents/PlugIns/CloudDriveFileProvider.appex/Contents/Resources"
if [ -f "$DIST_DIR/CloudDrive.app/Contents/Resources/AppIcon.icns" ]; then
    cp "$DIST_DIR/CloudDrive.app/Contents/Resources/AppIcon.icns" "$DIST_DIR/CloudDrive.app/Contents/PlugIns/CloudDriveFileProvider.appex/Contents/Resources/"
fi
cp "$SCRIPT_DIR/activate.sh" "$DIST_DIR/"
cp "$SCRIPT_DIR/upgrade.sh" "$DIST_DIR/"
cp "$SCRIPT_DIR/migrate-v0.1.1.sh" "$DIST_DIR/"
cp "$SCRIPT_DIR/inspect-legacy-v0.1.1.sh" "$DIST_DIR/"
cp "$SCRIPT_DIR/verify-app-trust.sh" "$DIST_DIR/"
cp "$SCRIPT_DIR/verify-development-launch.sh" "$DIST_DIR/"
cp "$SCRIPT_DIR/verify-release-identity.sh" "$DIST_DIR/"
cp "$SCRIPT_DIR/backup-secure-envelope-upgrade.sh" "$DIST_DIR/"
chmod +x "$DIST_DIR/activate.sh" "$DIST_DIR/upgrade.sh" "$DIST_DIR/migrate-v0.1.1.sh" "$DIST_DIR/inspect-legacy-v0.1.1.sh"

# 2.5 使用本机开发证书签名（从内到外：先 appex 后主程序）
# 目的：分发包自带有效签名，目标机无需 ad-hoc 重签即可保留 App Group/Sandbox 授权，
# 避免「未签名/ ad-hoc 沙盒应用被 macOS 判定为不可信而移除」。
#
# 关键校验：钥匙串可能同时存在多张（不同 Team 的）Apple Development 证书。
# 分发包必须用 Team = 5M96Q46T25 的证书签名，才能与 App Group
# 5M96Q46T25.group.net.aabg.CloudDrive 匹配；签错 Team 会产出
# 目标机 App Group 授权无效的坏包（历史故障）。因此逐一枚举候选证书，
# 用临时文件试签并读取 codesign 输出的 TeamIdentifier，只选 Team 匹配的那张。
REQUIRED_TEAM_ID="5M96Q46T25"
echo "🔐 正在使用开发证书签名 App 与扩展 / Signing with development certificate..."

SIGN_IDENTITY=""
# Explicit opt-in for official notarization. The caller configures their own
# notarytool keychain profile; never inspect credentials or auto-create one.
NOTARY_PROFILE="${CLOUDDRIVE_NOTARY_PROFILE:-}"
CERT_KIND='Apple Development:'
SIGN_OPTIONS=()
if [[ -n "$NOTARY_PROFILE" ]]; then
    CERT_KIND='Developer ID Application:'
    SIGN_OPTIONS=(--options runtime --timestamp)
fi
# find-identity 输出形如 "  1) <HASH> \"name\""，需先去掉序号前缀再取 hash。
CANDIDATE_HASHES=$(security find-identity -p codesigning -v 2>/dev/null | grep -F "$CERT_KIND" | grep -E '"[[:space:]]*$' | sed -E 's/^[[:space:]]*[0-9]+\)[[:space:]]*//' | awk '{print $1}' || true)
if [ -z "$CANDIDATE_HASHES" ]; then
    echo "❌ 未找到所需签名证书类型：$CERT_KIND"
    echo "   No signing certificate of the required type found. Configure it in Xcode first."
    exit 1
fi

TEAM_PROBE_FILE=$(mktemp /tmp/clouddrive_pkg_team_probe.XXXXXX)
for CERT_HASH in $CANDIDATE_HASHES; do
    rm -f "$TEAM_PROBE_FILE"
    touch "$TEAM_PROBE_FILE"
    CERT_TEAM=""
    if codesign --force --sign "$CERT_HASH" "$TEAM_PROBE_FILE" >/dev/null 2>&1 &&
       codesign --verify --strict "$TEAM_PROBE_FILE" >/dev/null 2>&1; then
        CERT_TEAM=$(codesign -dv "$TEAM_PROBE_FILE" 2>&1 | awk -F= '/^TeamIdentifier=/ {print $2}' | head -n 1)
    fi
    if [ "$CERT_TEAM" = "$REQUIRED_TEAM_ID" ]; then
        # Pin the validated fingerprint; duplicate common names may select a revoked certificate.
        SIGN_IDENTITY="$CERT_HASH"
        echo "   ✓ 证书 Team 校验通过 / Certificate Team verified: $REQUIRED_TEAM_ID"
        break
    fi
done
rm -f "$TEAM_PROBE_FILE"

if [ -z "$SIGN_IDENTITY" ]; then
    echo "❌ 未找到 Team 为 ${REQUIRED_TEAM_ID} 的有效 $CERT_KIND 证书。"
    echo "   分发包必须使用与 App Group（${REQUIRED_TEAM_ID}.group.net.aabg.CloudDrive）匹配的证书签名，"
    echo "   否则目标机上 App Group 授权将无效。请在钥匙串中配置/登录该 Team 的开发证书后重试。"
    echo "   No required signing certificate with Team ID ${REQUIRED_TEAM_ID} found."
    echo "   The distributed package must be signed with the certificate matching the App Group"
    echo "   (${REQUIRED_TEAM_ID}.group.net.aabg.CloudDrive); signing with any other team would produce"
    echo "   a package whose App Group entitlement is invalid on target machines."
    echo "   Please configure/sign in with a development certificate from Team ${REQUIRED_TEAM_ID} and retry."
    exit 1
fi
echo "   使用证书 / Using certificate: $SIGN_IDENTITY"
EXT_PATH_DIST="$DIST_DIR/CloudDrive.app/Contents/PlugIns/CloudDriveFileProvider.appex"
# All embedded native libraries must share the application signing identity.
for lib in libCloudDriveNFS.dylib libnfs.18.dylib libCloudDriveSMB.dylib libsmb2.7.dylib; do
  codesign --force --sign "$SIGN_IDENTITY" "${SIGN_OPTIONS[@]}" "$NFS_FRAMEWORKS/$lib"
done
# MSAL is a dynamic vendor framework; sign the nested code before the outer app.
MSAL_FRAMEWORK="$NFS_FRAMEWORKS/MSAL.framework"
test -d "$MSAL_FRAMEWORK" || { echo "Missing bundled MSAL framework" >&2; exit 1; }
codesign --force --sign "$SIGN_IDENTITY" "${SIGN_OPTIONS[@]}" "$MSAL_FRAMEWORK"
codesign --verify --strict "$MSAL_FRAMEWORK"
codesign --force --sign "$SIGN_IDENTITY" "${SIGN_OPTIONS[@]}" \
    --entitlements "$REPO_ROOT/Sources/CloudDriveFileProvider/CloudDriveFileProvider.entitlements" \
    "$EXT_PATH_DIST"
codesign --force --sign "$SIGN_IDENTITY" "${SIGN_OPTIONS[@]}" \
    --entitlements "$REPO_ROOT/Sources/CloudDriveQuickAction/CloudDriveQuickAction.entitlements" \
    "$DIST_DIR/CloudDrive.app/Contents/PlugIns/CloudDriveQuickAction.appex"
codesign --force --sign "$SIGN_IDENTITY" "${SIGN_OPTIONS[@]}" \
    --entitlements "$REPO_ROOT/Sources/CloudDrive/CloudDrive.entitlements" \
    "$DIST_DIR/CloudDrive.app"
if ! codesign --verify --deep --strict "$DIST_DIR/CloudDrive.app"; then
    echo "❌ 签名验证失败，禁止打包和安装 / Signature verification failed; refusing packaging and installation." >&2
    exit 1
fi
echo "   ✓ 签名校验通过 / Signature verified"

# A Developer ID candidate can be notarized only when the owner explicitly
# configures an existing authorized profile. No automatic submission otherwise.
if [[ -n "$NOTARY_PROFILE" ]]; then
    NOTARY_DIR=$(mktemp -d /tmp/clouddrive_notary.XXXXXX)
    trap 'rm -rf "$NOTARY_DIR"' EXIT
    /usr/bin/ditto -c -k --sequesterRsrc --keepParent "$DIST_DIR/CloudDrive.app" "$NOTARY_DIR/CloudDrive.zip"
    xcrun notarytool submit "$NOTARY_DIR/CloudDrive.zip" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DIST_DIR/CloudDrive.app"
    xcrun stapler validate "$DIST_DIR/CloudDrive.app"
    rm -rf "$NOTARY_DIR"
    trap - EXIT
fi

# A revoked signer may pass codesign --verify. Validate the actual signer;
# a non-notarized development candidate is labeled as such, not as approved.
bash "$SCRIPT_DIR/verify-app-trust.sh" "$DIST_DIR/CloudDrive.app" --prepare
verify_package_versions "$DIST_DIR/CloudDrive.app" "$REQUESTED_BUILD_NUMBER" || { echo "Signed bundle versions could not be verified; refusing package." >&2; exit 1; }

echo "🔍 验证架构 / Verified architectures:"
echo "   - App:       $(lipo -info "$DIST_DIR/CloudDrive.app/Contents/MacOS/CloudDrive" | sed 's/Architectures in the fat file: .* are: //; s/Non-fat file: .* is architecture: //')"
echo "   - Extension: $(lipo -info "$DIST_DIR/CloudDrive.app/Contents/PlugIns/CloudDriveFileProvider.appex/Contents/MacOS/CloudDriveFileProvider" | sed 's/Architectures in the fat file: .* are: //; s/Non-fat file: .* is architecture: //')"

# 生成中英双语详细说明文件 / Generate bilingual README.txt
cat << 'EOF' > "$DIST_DIR/README.txt"
================================================================================
CloudDrive - Native macOS File Provider for standard storage protocols and Cryptomator
面向标准存储协议与 Cryptomator 的原生 macOS File Provider 客户端
================================================================================

[English]
Native macOS File Provider for Cryptomator + WebDAV, S3, SMB2/3, FTP, explicit FTPS and NFSv3 — encrypted files appear directly in Finder and download only when opened. Free and open source.
GitHub: https://github.com/dokisekai/CloudDrive

Pro-Tip: Pair with Alist (https://github.com/alist-org/alist) to turn 30+ cloud drives
(OneDrive, Google Drive, Baidu, Quark, 115, PikPak, S3, etc.) into Cryptomator-encrypted
native Finder virtual disks with on-demand streaming!

This standalone package is pre-built for Mac users without Xcode.

Quick Installation Steps:
1. Extract the complete ZIP into a new folder. Do not drag over an existing app.
2. Run the bundled activation script "activate.sh" in Terminal:
   bash activate.sh
   (Or: chmod +x activate.sh && ./activate.sh)
   First installs are copied by the script; a different installed build is
   explicitly rejected. After sync completes, run bash activate.sh --upgrade
   The updater detects a development signature and checks normal macOS launch authorization
   for supported same-identity, same-schema builds. Older versions without
   the upgrade maintenance protocol require a verified maintainer migration.
   The original unsigned v0.1.1 package is not a compatible in-place upgrade.
   Preserve the complete old app, preference plist and old data containers separately.
   First install/activate the new signed app, then quit it without creating vaults.
   Only after read-only inspection permits a configuration-only import, use:
   bash migrate-v0.1.1.sh --old-app /path/to/saved/CloudDrive.app \
        --config-plist /path/to/saved/preferences.plist \
        --data-root /path/to/saved/old/data
   Repeat --data-root for each additional saved old data container. The importer
   refuses existing new vaults/domains, active processes, pending or unknown legacy
   data, and incompatible records. It never imports passwords, Keychain, OAuth grants,
   caches or queued operations. Reauthorize then verify remote data before mounting.
   The script never replaces or executes the old app, deletes original data or reuses old domains.
3. The script verifies signature integrity, the same Team and positive
   certificate revocation status before preparing a development candidate.
   A valid unnotarized Apple Development build may require a separate normal
   macOS first-launch decision; the script does not grant this or remove quarantine.
4. Revoked, damaged or untrusted signatures are rejected. Formal distribution
   with Developer ID and Apple notarization is available separately.
5. After activation, CloudDrive will launch in the top-right menu bar.
   Add and unlock your configured storage vault to see it appear directly under Locations
   in Finder!

System Requirements: macOS 15.1 (Sequoia) or later, Universal 2 (Apple Silicon or Intel Mac).

--------------------------------------------------------------------------------

[简体中文]
面向 Cryptomator 与 WebDAV、S3、SMB2/3、FTP、显式 FTPS、NFSv3 的原生 macOS File Provider — 加密文件直接在访达 (Finder) 中显示，仅在打开时按需流式下载。完全免费且开源。
开源地址: https://github.com/dokisekai/CloudDrive

黄金搭档：搭配 Alist (https://github.com/alist-org/alist) 可将百度网盘、夸克网盘、阿里云盘、
115、OneDrive、Google Drive、PikPak、天翼云等数十种网盘一网打尽，秒变原生零知识加密访达虚拟盘！

本分发包已预编译就绪，专为无需安装 Xcode 开发工具链的 Mac 用户准备。

安装使用步骤：
1. 将完整 ZIP 解压到新的文件夹。已有旧版时，请勿直接拖放覆盖。
2. 打开终端，进入解压目录并运行本包附带的激活脚本：
   bash activate.sh
   （或直接在终端输入：chmod +x activate.sh && ./activate.sh）
   首次安装由脚本复制应用；如果已安装不同构建，脚本明确停止，不会覆盖或启动旧版。
   同步完成后运行 bash activate.sh --upgrade；脚本自动识别开发签名并验证正常系统启动。
   仅支持同签名身份和同数据 schema、
   具备维护协议的版本。未带维护协议的旧版须经维护者验证后一次性迁移。
   最早无正式签名的 v0.1.1 不能原地覆盖升级。请完整另存旧 App、配置 plist 和旧数据容器，
   先激活新的预签名应用，不创建保险库，退出主程序。通过只读检查后，可运行一次性配置导入：
   bash migrate-v0.1.1.sh --old-app /path/to/saved/CloudDrive.app \
        --config-plist /path/to/saved/preferences.plist \
        --data-root /path/to/saved/old/data
   多个旧数据容器分别传 --data-root。新版库或域已存在、进程未退出、有未完成数据或未知状态
   等情况一律拒绝。不会迁移密码、钥匙串、OAuth 授权、缓存或队列，不执行或覆盖旧 App，也不会
   删除旧数据或复用旧 Finder 域。导入后重新授权，检查云端数据，再挂载。
3. 先验证完整签名、正确 Team 和证书未撤销，再准备普通 Apple Development 未公证开发包。
   首次启动由 macOS 和用户决定；脚本保留安全属性，不清除隔离标记、不重签或自动放行。
4. 已撤销、损坏或不可信签名一律拒绝；正式分发公证是独立可选流程。
5. 激活完成后，CloudDrive 将自动在屏幕右上角菜单栏启动。
   在应用中添加并解锁标准存储协议的 Cryptomator 保险库后，访达侧边栏的【位置】将立即
   呈现原生虚拟磁盘！

系统要求：macOS 15.1 (Sequoia) 或更高版本，支持 Apple Silicon 及 Intel 芯片。
================================================================================
EOF

# 3. 复制文档到分发包 / Copy documentation to distribution package
DOCS_DIR="$DIST_DIR/docs"
mkdir -p "$DOCS_DIR"

# The release bundle contains end-user materials only; internal acceptance logs,
# architecture archives, developer notes and test fixture paths stay in the repo.
cp "$REPO_ROOT/docs/guides/upgrade-guide.zh-CN.md" "$DOCS_DIR/升级指南.md"
cp "$REPO_ROOT/docs/guides/upgrade-guide.en.md" "$DOCS_DIR/Upgrade-Guide.md"
cp "$REPO_ROOT/docs/guides/distribution-troubleshooting.zh-CN.md" "$DOCS_DIR/故障排查手册.md"
cp "$REPO_ROOT/docs/guides/distribution-troubleshooting.en.md" "$DOCS_DIR/Distribution-Troubleshooting.md"
cp "$REPO_ROOT/docs/guides/usage-guide.zh-CN.md" "$DOCS_DIR/使用指南.md"
cp "$REPO_ROOT/docs/guides/usage-guide.en.md" "$DOCS_DIR/Usage-Guide.md"
cp "$REPO_ROOT/docs/guides/legacy-migration-user.md" "$DOCS_DIR/v0.1.1-Migration.md"
cp "$REPO_ROOT/docs/releases/v0.2.0.md" "$DOCS_DIR/Release-Notes.md"

echo "📄 文档已复制到分发包 / Documentation copied to distribution package"

# 4. 压缩为 zip
ZIP_NAME="CloudDrive-macOS-${CONFIGURATION}.zip"
if [ "${CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION:-0}" = 1 ]; then
    ZIP_NAME="CloudDrive-macOS-${CONFIGURATION}-fixture-admission.zip"
    printf '\nFIXTURE-ONLY ACCEPTANCE BUILD. Not for distribution.\n仅限隔离测试库验收，不用于发布。\n' >> "$DIST_DIR/README.txt"
fi
rm -f "$REPO_ROOT/build/$ZIP_NAME"
echo "🗜️ 正在压缩生成 $ZIP_NAME ..."
# Include every file required by activate.sh and verify the archive entries.
RELEASE_TOP_LEVEL_ITEMS=(CloudDrive.app activate.sh upgrade.sh migrate-v0.1.1.sh inspect-legacy-v0.1.1.sh verify-app-trust.sh verify-development-launch.sh verify-release-identity.sh backup-secure-envelope-upgrade.sh README.txt docs/)
(cd "$DIST_DIR" && zip -r -q -y "$REPO_ROOT/build/$ZIP_NAME" "${RELEASE_TOP_LEVEL_ITEMS[@]}")
for required in activate.sh upgrade.sh migrate-v0.1.1.sh inspect-legacy-v0.1.1.sh verify-app-trust.sh verify-development-launch.sh verify-release-identity.sh; do
    if ! unzip -l "$REPO_ROOT/build/$ZIP_NAME" "$required" >/dev/null; then
        echo "Release archive missing required script: $required" >&2
        exit 1
    fi
done

echo "=================================================="
echo "✅ 打包完成！/ Packaging succeeded!"
echo "   👉 $REPO_ROOT/build/$ZIP_NAME"
echo "=================================================="
