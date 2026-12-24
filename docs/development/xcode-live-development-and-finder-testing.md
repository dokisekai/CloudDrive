# Xcode 实时开发、Finder 扩展与发布验收标准

> 2026-12-24 定稿。日常开发不再每次打 ZIP、编译双架构、重复清空/重建挂载。默认增量编译并启动本机签名产物，按修改范围验证；只有正式发布或用户明确要求全量时才运行全量门禁。

## 1. 两条工作流

| | 日常开发与实机验证 | 正式发布 |
|---|---|---|
| 编译 | Xcode 增量；当前 Mac 原生架构（Apple Silicon arm64） | Release；arm64 + x86_64 |
| 启动 | Xcode Run，核对当前主程序与扩展身份及路径 | 已校验签名 Release，正常安装/启动 |
| 测试 | 修改影响范围内的单元、专项、真实 Finder/真实协议 | 全量回归、六协议资格、对应 Finder 验收 |
| 产物 | 本地签名 .app，无需 ZIP、无需每次生成分发包 | 正式签名 .app、ZIP、版本记录、Git 提交推送 |
| 数据 | 保留原域，操作隔离合成库 | 保留原域与钥匙串；不拿业务文件做验收 |

苹果官方示例 [Synchronizing files using file provider extensions](https://developer.apple.com/documentation/fileprovider/synchronizing-files-using-file-provider-extensions) 使用 Xcode 在 Mac 启动包含扩展的应用。Finder 与扩展的通信由 macOS File Provider 系统负责，不依赖 ZIP 文件。

## 2. 日常 Xcode 实时开发步骤

1. 在主仓库中打开 `CloudDrive.xcodeproj`，选择共享 scheme `CloudDrive`，Run 目的地选择 My Mac（本机架构）。`CloudDriveFileProvider` scheme 用于调试扩展；也可在 Xcode 中附加到实际运行的 File Provider 进程。
2. 默认共享 CloudDrive Run scheme 使用 Release（本机增量，仅当前架构），保留已启用正式库的命名空间能力；隔离 Debug 测试不能接管正式域。首次本机 Run 前准备 scripts/build-direct-nfs-bridge.sh 和 scripts/build-direct-smb-bridge.sh 的本机桥接产物；Xcode 原生 Embed Frameworks / CodeSignOnCopy 复用这些产物并以同一 Apple Development 身份签名，无自定义签名脚本，不关闭构建沙盒。日常界面验收 Run 默认不附加 LLDB，若需断点再启用 Debug executable。已确认旧调试会话可能在 Replace 后残留，启动前/后务必核对只有一个正常主进程；不得让两个实例写同一库。
3. 首次解析依赖后，使用 `scripts/verify-cryptolib-version.sh` 核验 3.1.0 官方提交；旧 1.1.0 补丁已退休。见 [升级说明](cryptolib-3.1-upgrade.md)。复用固定开发 DerivedData，正常增量 Build/Run，不默认 Clean。
4. 保持主程序和嵌入扩展的 Team、Bundle ID、App Group、授权及 Keychain 身份一致；不要使用 ad-hoc 签名冒充正常开发身份。正常已有用户批准的 Xcode 开发签名即可，不绕过 macOS Gatekeeper/系统交互。
5. Xcode Run 成功不代表 Finder 已加载本轮扩展：核验实际运行主程序、`.appex` 路径、签名和准确域 UUID；最好记录产物时间及哈希。**不能并行使用两个同 Bundle ID 的 app 各自写同一加密库**。如系统仍引用旧 /Applications 副本，不测试、不删除域、不重置数据库，使用项目经过验证的签名部署/启动流程切换到唯一有效产物。可进一步实现经签名验证的本机快速部署入口；它不需要生成 ZIP，也不需要双架构。
6. 在一个合成挂载中确认新扩展接收到一次真实 Finder 查询/操作，再检查本轮源码对应的日志/事件及队列。若 Finder 原生菜单、状态显示或布局改变，重新获取 Finder 界面，不用旧截图作为证明。

命令行等价编译可使用（仅编译，启动仍走 Xcode 正常 Run 或验证过的启动流程）：

```sh
xcodebuild -project CloudDrive.xcodeproj -scheme CloudDrive   -configuration Debug -destination 'platform=macOS,arch=arm64'   -derivedDataPath .build/dev-xcode build
```

真实正式路径将 `Debug` 换为 `Release`，同时核验编译准入和签名。Intel Mac 改用对应架构。若仅编译 mock/test runner 使用 `swift build --target <Name>`，不可声称已经实机验证扩展。

只读核验示例：

```sh
pluginkit -m -A -D -i net.aabg.CloudDrive.CloudDriveFileProvider
ps -axo pid,command | grep 'CloudDriveFileProvider.appex/Contents/MacOS/CloudDriveFileProvider'
fileproviderctl evaluate "$HOME/Library/CloudStorage/CloudDrive-CD-Live-WebDAV/<unique-test-item>"
```

以实际系统进程路径、确切挂载 URL 和回执为准；系统可能按需启动扩展，不可仅凭注册列表认定已运行。正常域无需卸载重建、清空 File Provider 数据、重置 App Group 或删除钥匙串。

## 3. 本轮范围内回归

- 只改 UI：主应用 Xcode 编译，新 UI 真机查看，相关交互/状态专项；不默认跑全部网络测试。
- 只改一项能力（上传、删除、重命名等）：针对该能力、受影响的公共抽象及相邻风险场景，先复现，修复并复测；根据变更选 `./scripts/test.sh <suite-or-group>`（名称见 [测试验收索引](../testing/README.md)）。
- 特定网盘驱动：该协议的真实隔离环境，必要时连同共同层的专项。
- 同步、加密、队列、版本、文件身份等核心变更：明确风险与依赖，挑选覆盖真实失败模式的专项目录和必要协议；发现跨模块风险扩大时扩大到实际受影响的范围。用户没有要求全量时，不因每次修改自动触发全量。正式发布仍执行全部发布门禁，不能以专项绿替代发布绿。
- 文档/测试编排变更：链接、语法、干跑与新增测试行为即可，不重复构建产品。

## 4. 自动 Finder 验收不受打包方式影响

自动测试针对真实已挂载的 File Provider 域和当前运行的扩展，而不是 ZIP。两类入口仍保留：

- `scripts/run-finder-operation-matrix.py`：真实 File Provider 挂载上的无人值守文件操作及密文验证（不是 Finder UI 手势）。
- `scripts/finder-native-cua-workflow.js`：经授权的真实 Finder UI 自动化，以实际窗口和选中项为准。使用新唯一样本、独立日志，精确匹配域 UUID、URL、稳定 ID、系统原生上传/下载状态、远端密文哈希与内容。系统要求人工权限或永久删除最终确认时停住并获得明确批准。

完整步骤见 [Finder 原生自动验收运行手册](../testing/finder-native-automation-runbook.md)。如果 Mac 锁屏、系统未授权、服务离线或扩展/挂载不是本轮版本，未完成的真实 UI 测试单独标记待验证，不能把挂载路径的脚本操作冒充 UI 通过。

## 5. 正式发布才做

1. 确认所有专项和影响范围内的实机验收通过，用户要求时运行全量；发布执行 `./scripts/test-reliability-gates.sh all` 及必要真实 Finder 验收。
2. 拉取远端最新代码、解决合并、保护其他人的未提交改动；核验 Release 正式准入/fixture隔离及真实协议资格。
3. 执行 `./scripts/package.sh Release` 生成 Universal 签名 .app 和 ZIP；核对真实编译标志、双架构、证书有效性、观察到的签名身份与所有资源。正常签名部署/启动，验证现有域仍能正常使用（业务数据只读确认，写入测试只用合成库）。
4. 核对测试证据、文档、提交范围，提交推送并 fetch 验证。已启用管理区的正式库不能降级到不支持其命名空间的旧测试包。

## 6. 经验证的边界

此次六协议实际 Finder 验收证明真实扩展可执行完整上传、移入废纸篓和撤销；正式候选核心 Release 已通过184项回归，六协议真实协议资格通过。新的固定 DerivedData 增量开发流程是后续规范，第一次采用时仍需验证实际运行扩展路径及正式功能配置，不能把未来首轮 Xcode Run 说成已经实测。
