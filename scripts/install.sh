#!/bin/bash
set -e

# ==============================================================================
# CloudDrive 一键构建、签名与安装脚本 (支持任意 Mac 电脑)
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

# Compare old signing identity before replacing an app that owns local
# encrypted metadata and the File Provider domains. An explicit saved
# requirement directory can be used when macOS removed the old bundle.
if [[ -z "${CLOUDDRIVE_SIGNING_CONTINUITY_DIR:-}" && -d /Applications/CloudDrive.app ]]; then
    CONTINUITY_TMP=$(mktemp -d)
    trap 'rm -rf "$CONTINUITY_TMP"' EXIT
    for component in /Applications/CloudDrive.app /Applications/CloudDrive.app/Contents/PlugIns/CloudDriveFileProvider.appex /Applications/CloudDrive.app/Contents/PlugIns/CloudDriveQuickAction.appex; do
        requirement="$CONTINUITY_TMP/$(basename "$component").requirement"
        /usr/bin/codesign -d -r- "$component" 2>&1 | sed -n 's/^designated => //p' > "$requirement"
        [[ -s "$requirement" ]] || { echo "Unable to verify old signing identity, refusing update." >&2; exit 1; }
    done
    export CLOUDDRIVE_SIGNING_CONTINUITY_DIR="$CONTINUITY_TMP"
fi

echo "=================================================="
echo "🚀 开始构建 CloudDrive 并安装到 /Applications"
echo "=================================================="

# 检测 xcodebuild 路径
if [ -x "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild" ]; then
    XCODEBUILD="/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild"
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
elif command -v xcodebuild >/dev/null 2>&1; then
    XCODEBUILD="xcodebuild"
else
    echo "❌ 未找到 xcodebuild，请确保已安装 Xcode。"
    exit 1
fi

if [ "${CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION:-0}" = 1 ]; then
    # Opt-in reuse of a previous isolated signed fixture build. The default
    # remains a fresh build. Never reuse arbitrary paths or non-fixture outputs;
    # package.sh still verifies the current compiler definition and signatures.
    if [ -n "${CLOUDDRIVE_REUSE_LIVE_DERIVED_DATA:-}" ]; then
        REUSE_DIR="$(cd "$CLOUDDRIVE_REUSE_LIVE_DERIVED_DATA" && pwd -P)"
        case "$REUSE_DIR" in
            "$REPO_ROOT"/.build/live-install.*) ;;
            *) echo "Refusing non-fixture DerivedData reuse" >&2; exit 1 ;;
        esac
        if [ ! -f "$REUSE_DIR/build.log" ] || ! grep -E '(-D[[:space:]]+CLOUDDRIVE_LIVE_FIXTURE_ADMISSION|-DCLOUDDRIVE_LIVE_FIXTURE_ADMISSION)' "$REUSE_DIR/build.log" >/dev/null; then
            echo "Previous fixture compiler log missing; refusing reuse" >&2; exit 1
        fi
        cp "$REUSE_DIR/build.log" "$REUSE_DIR/build-before-reuse-$(date +%Y%m%d-%H%M%S).log"
        export CLOUDDRIVE_PACKAGE_DERIVED_DATA="$REUSE_DIR"
    else
        export CLOUDDRIVE_PACKAGE_DERIVED_DATA="$(mktemp -d "$REPO_ROOT/.build/live-install.XXXXXX")"
    fi
    export CLOUDDRIVE_PACKAGE_BUILD_LOG="$CLOUDDRIVE_PACKAGE_DERIVED_DATA/build.log"
    "$XCODEBUILD" -resolvePackageDependencies -scheme CloudDrive -derivedDataPath "$CLOUDDRIVE_PACKAGE_DERIVED_DATA"
    bash "$SCRIPT_DIR/verify-cryptolib-version.sh" "$CLOUDDRIVE_PACKAGE_DERIVED_DATA/SourcePackages/checkouts/cryptolib-swift"
    bash "$SCRIPT_DIR/package.sh" Release
    APP_PATH="$REPO_ROOT/build/dist-fixture-admission/CloudDrive.app"
    codesign --verify --deep --strict "$APP_PATH"
else
# 1. 不在候选版本通过安全门禁之前关闭旧实例。

# 2. 解析 SPM 依赖包
echo "📦 解析 Swift Package 依赖..."
"$XCODEBUILD" -resolvePackageDependencies -scheme CloudDrive 2>&1 | grep -E "(Resolving|Fetching|Completed)" || true

# 3. The pinned upstream 3.1.0 has checked stream EOF and cancellation.
# The package build verifies the exact dependency revision.

# 4. Use the same qualified, signed universal Release artifact as distribution.
# The Debug build is reserved for explicit developer/test use and is not an
# upgrade path for a vault with durable managed namespace/trash records.
bash "$SCRIPT_DIR/package.sh" Release
APP_PATH="$REPO_ROOT/build/dist/CloudDrive.app"
codesign --verify --deep --strict "$APP_PATH"

fi

# 8. Verify before touching any existing installation or running process.
bash "$SCRIPT_DIR/verify-app-trust.sh" "$APP_PATH"
killall CloudDrive 2>/dev/null || true
killall CloudDriveFileProvider 2>/dev/null || true

# 8. 覆盖安装到 /Applications
echo "📂 安装到 /Applications/CloudDrive.app..."
rm -rf /Applications/CloudDrive.app
cp -R "$APP_PATH" /Applications/
bash "$SCRIPT_DIR/verify-app-trust.sh" /Applications/CloudDrive.app --prepare
if ! bash "$SCRIPT_DIR/verify-app-trust.sh" /Applications/CloudDrive.app --require-gatekeeper; then
    echo "开发签名候选已安装，但 Gatekeeper 尚未批准启动。保留系统安全属性，请用户通过正常 macOS 首次启动流程自行决定；未启动或注册扩展。" >&2
    exit 1
fi

# 9. 刷新 LaunchServices 与 PlugInKit 注册
echo "🔄 注册 App 与 FileProvider Extension..."
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/CloudDrive.app
pluginkit -a /Applications/CloudDrive.app/Contents/PlugIns/CloudDriveFileProvider.appex
pluginkit -e use -i net.aabg.CloudDrive.CloudDriveFileProvider 2>/dev/null || true

# 10. 重启系统服务（先优雅停止 FPCKService，避免 fileproviderd 内部 engine_state SQLite 锁死进入 DeadEnd）
echo "🔄 重启 fileproviderd 和 Finder..."
killall -TERM FPCKService 2>/dev/null || true
killall -TERM fileproviderd 2>/dev/null || true
sleep 1
killall Finder 2>/dev/null || true

# 11. 启动 CloudDrive 并前台展示窗口
echo "🎉 正在启动 CloudDrive..."
sleep 1
open -a /Applications/CloudDrive.app
sleep 2
# open may return success even when macOS terminates or moves the bundle.
if [[ ! -d /Applications/CloudDrive.app ]] || ! pgrep -x CloudDrive >/dev/null; then
    echo "❌ 系统未保持 CloudDrive 运行；安装未完成，请检查签名及系统安全日志。" >&2
    exit 1
fi
bash "$SCRIPT_DIR/verify-app-trust.sh" /Applications/CloudDrive.app --require-gatekeeper
osascript -e '
tell application "CloudDrive" to activate
tell application "System Events"
    tell process "CloudDrive"
        set frontmost to true
    end tell
end tell' 2>/dev/null || true

echo "=================================================="
echo "✨ 安装完成！CloudDrive 虚拟盘将自动加载到访达侧边栏。"
echo "=================================================="
