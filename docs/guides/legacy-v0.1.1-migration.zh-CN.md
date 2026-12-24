# CloudDrive 历史预览版 v0.1.1 的专项迁移

## 适用范围与实物证据

此文针对 [GitHub v0.1.1 历史预览发布](https://github.com/dokisekai/CloudDrive/releases/tag/v0.1.1)，不是当前正常的同签名、同存储结构自动升级。

| 检查项 | GitHub 原始历史版 | 当前版本 |
|---|---|---|
| GitHub tag 指向 | `d4794e27080cbcb96a1043790831292c09777091` | 使用当前发布 commit |
| 私有仓库同名 tag | `c16f306010179bd35bb3e26162e05aa2adc20e34`，不是 GitHub 公开同名 tag | 不得以该私有 tag 代替公开发布验证 |
| 发布包 | `CloudDrive.app.zip`，4,039,194 字节 | 正式签名、完整性及升级协议检查 |
| App 内部版本 | 主 App、File Provider 均为 1.0/build 1 | 以新包内实际版本及升级协议为准 |
| CPU 架构/实际签名 | 主 App、File Provider 均仅 x86_64，`codesign -dv/--verify --strict` 均报告未签名 | Apple Development 有效签名，固定 Team `5M96Q46T25` |
| Team 配置 | 公开源码 Xcode DEVELOPMENT_TEAM 为空；实际用户重签情况未知 | 固定 Team `5M96Q46T25` |
| App Bundle ID | `net.aabg.CloudDrive` | 相同 |
| File Provider Bundle ID | `net.aabg.CloudDrive.CloudDriveFileProvider` | 相同 |
| File Provider domain identifier | `vault-<vaultId>` | 相同格式，但不等于系统域所有权相同 |
| App Group | `group.net.aabg.CloudDrive` | `5M96Q46T25.group.net.aabg.CloudDrive` |
| Keychain | 旧组 Keychain、旧默认 Keychain 回退；服务 `net.aabg.CloudDrive` | 新组及新版安全凭据存储 |
| 注册中心 | UserDefaults 的 `saved_vaults` JSON Data（标准 defaults 优先、旧组其次），共享单库配置与历史 JSON 备份 | 加密 `registry.db` |
| 同步数据 | 旧 SQLite 同步队列、提交日志、旧元数据和 VFS 缓存 | 新队列、存储及同步 schema；升级不能直接混用 |

原包 SHA-256：

```
38c5aaa1bc6211f7292a324092443347990a255469ff3c47fc15006daf32f978
```

2026-12-24 对公开 tag 与原包进行静态检查，未安装或运行其可执行文件。原始未签名预览包不是可依赖的同签名旧正式版本。即便用户在历史上自行签过它，也必须核验该**实际安装包**的 Team、主 App 和扩展签名及 designated requirement；不能用源码签名配置或事后重签的测试产物代替实际安装身份。

## 迁移前保全数据

1. 不要直接覆盖旧 App、卸载旧 File Provider 域、删除 Group Container、清空队列、清空 Finder 缓存或回收站，也不要在另一台设备写入同一库。旧程序正常工作时，应先完成未同步的上传、移动、删除、冲突处理和未提交内容的人工导出；对云端进行只读抽查。
2. 在旧程序和其扩展停止写入、数据稳定后，取得完整独立备份，包括旧 App、实际旧偏好设置 plist、所有旧数据根（含 SQLite WAL/SHM、缓存与暂存文件）以及仍可读的本地唯一文件。备份含敏感数据，请妥善保管，**不要公开分享或上传**。只读预检程序不负责停止旧版本、建立备份或验证备份来源完整性。
3. 旧数据目录由公开旧源码的 `CloudDrivePaths` 决定：通常为 `~/Library/Group Containers/group.net.aabg.CloudDrive/.CloudDrive`；旧组访问失败可能退回旧 App 沙箱下的 `Library/Application Support/.CloudDrive` 或用户的 Application Support。这些是查找线索，不是授权自动访问或扫描整个用户目录。
4. 查找含 `saved_vaults` 的旧标准偏好设置（通常 `net.aabg.CloudDrive.plist`）或旧组偏好设置 plist。只有该主列表能证明哪些库曾被注册；不能仅凭散落的 `vault_config_<id>`、`active_vault_config`、`vault_config`、`active_vault_id` 或 `.clouddrive_config.json` 自动复活库。有多个配置来源且内容不同，应停止并人工辨别，不要自动合并。
5. 逐库同步数据在数据根下 `Vaults/<SHA256(vaultId UTF-8)>`，也可能存在历史全局队列/元数据。保留 `sync_queue.db`（包括 `sync_commit_journal`、移动源及依赖关系表）、`sync_metadata.db`、`vfs.db`、`Cache/metadata.db`、历史 JSON、缓存和暂存实物。不得把旧队列和操作日志直接重放到新版本。哪怕队列空，缓存也可能含本地唯一文件，必须保全。

## 只读前置报告（仅检查备份）

在 Mac 上执行：

```bash
bash scripts/inspect-legacy-v0.1.1.sh \
  --old-app "/path/to/backup/CloudDrive.app" \
  --data-root "/path/to/backup/.CloudDrive" \
  --config-plist "/path/to/backup/net.aabg.CloudDrive.plist"
```

实际存在多个旧数据根时，可重复 `--data-root`，多个旧配置来源可重复 `--config-plist`（必须一致）。不得对在线、正在被修改的旧数据库运行；应使用完整、静止的备份。此脚本不调用 Xcode/Python，不运行旧 App 或 File Provider、不读取钥匙串、不写 SQLite/容器、不输出库名、路径、密码或 Token。它仅检查原版内部版本、主/扩展身份、签名状态、有效主列表及逐库队列/元数据证据，以计数输出结果。

- `legacy_inspection=eligible_for_metadata_import_only`：说明所有明确提供的历史备份均通过此**有限的**前置检查，不等于云端一致性、直接覆盖安装或原生域接管已获验证。
- `legacy_inspection=refused`：资料不足、签名不能验证、库配置冲突、旧日志/队列仍待处理、数据库损坏或未知结构、WAL/SHM、缓存/暂存内容、缺失/重复逐库数据等。应保留备份，完成原版同步或人工恢复本地唯一内容，然后重新检查。绝不能为通过预检而删除未确认安全的旧数据。
- 即使签名被识别为 `verified-same-team`，仍会报告 `direct_upgrade=refused`，因为旧 App Group 和持久化协议确实不同。原始公开未签名包仅可用于历史元数据评估，不可能证明系统域归属。
- 缓存/下载状态、未处理同步事件、未知文件、缺失数据库的从未挂载库等无法自动证实无风险，本脚本保守拒绝。缺失或未知不视为已同步。

## 新版导入边界

只迁移已验证的库元数据（例如原有稳定 ID、名称、存储路径、供应商及非敏感配置、创建时间、是否加密）。存储配置必须去除旧秘密。本地安全书签应由当前系统重新授权；旧网络及库密码、OAuth Token、主密钥等不要写入中间文件或输出日志，无法安全读到同身份钥匙串时应重新输入或登录。旧运行状态（挂载/解锁）、同步进度、旧缓存文件、旧日志、旧 VFS 索引、占位与保留下载状态不能直接当成新版已同步状态。新版默认按未挂载/锁定状态处理并从云端重建元数据；先以只读方式确认连接到同一个真实库及同一 Cryptomator 目录，再启用正常写入。

旧 `CredentialStore` 还可能使用旧组的 `vault-credentials-<id>`、`storage-password-<id>` / `webdav-password-<id>` 和 `vault-password-<id>` 账户，以及旧组 defaults 和旧 domain.userInfo 中的历史秘密。预检工具**不访问它们**，也不得将此历史存储当作可信的密码导出渠道。

## 原生 Finder 域和后续正常升级

仅对实际签名及系统域所有权均已验证相符的旧安装，可在隔离环境设计并验证 Apple File Provider 的临时断开（[disconnect](https://developer.apple.com/documentation/fileprovider/nsfileprovidermanager/disconnect(reason:options:completionhandler:))，`.temporary`）与 [reconnect](https://developer.apple.com/documentation/fileprovider/nsfileprovidermanager/reconnect(completionhandler:)) 流程。升级前停止旧端写入、检查全部未提交状态、保全旧组数据，验证新版新组完整迁移后方可接管；任何阶段失败应保持原数据和 App 可恢复。不能将临时断开与删除/重新添加系统域混淆，也不能将 Apple 测试调试接口用于生产。

对于未知签名、个人重新签名、无签名或系统拒绝接管的历史域，**不保证**原 Finder 域、已下载状态、固定下载状态、旧 ID 在系统名称空间内的所有权或本地占位继承。应先安全导入库配置、重新授权并确认云端内容，然后由用户决定如何处理旧域；禁止在迁移中静默删除旧域或本地内容。

正式的同签名、同 schema 自动升级见 [新版升级指南](upgrade-guide.zh-CN.md)。从原始 v0.1.1 真实运行旧扩展到新版保持原域的一次性迁移，不属于已实测通过的路径；公开旧包既未签名又仅 x86_64，重签/改编架构的合成兼容测试不能取代真实迁移验收。

专项回归：`bash scripts/test-legacy-v0.1.1-inspection.sh`（只创建隔离的合成 App 和 SQLite，旧 App 不执行）。

也可显式提供原始公开 ZIP 解包的旧 App：`bash scripts/test-legacy-v0.1.1-inspection.sh --old-app "/path/to/original/CloudDrive.app"`。2026-12-24 已用 SHA-256 与上文一致的公开实际发布包执行此项，配合合成历史数据通过身份识别和拒绝用例；没有执行旧程序或接触真实旧库，亦没有证明真实 Finder 域接管成功。

## 2026-12-25 实机发现：旧版双沙箱回退

公开的 v0.1.1 ZIP（原始 SHA-256 如上）已在 Apple Silicon Mac 的正常 /Applications 安装路径尝试启动，主程序和 File Provider 均未签名、系统拒绝启动；本机 Rosetta 可运行 Intel 程序。此结果不能用同 tag 的重新签名构建替代。该 tag 的 ARM64 Apple Development 重建版已通过本地 WebDAV 创建加密库、真实 Finder 粘贴、云端密文生成、样本 SHA-256 一致、正常卸载。

重建版实测因历史 App Group 不可用，主程序与 File Provider 分别回退到各自沙箱的 Application Support/.CloudDrive；同一稳定库 ID 可能同时有两份数据库。此前只接受唯一命名空间且拒绝全部 WAL 的预检无法覆盖此真实场景。现在可以明确使用：

```bash
bash scripts/inspect-legacy-v0.1.1.sh --fallback-snapshots \
  --old-app "/path/to/saved/CloudDrive.app" \
  --config-plist "/path/to/saved/old/preferences.plist" \
  --data-root "/path/to/complete/main-sandbox-backup" \
  --data-root "/path/to/complete/provider-sandbox-backup"
```

提供完整已停止的备份，不得手工删除 WAL、缓存或其他历史数据来让检查通过。每份已注册库命名空间均独立验证；包含已提交 WAL 的数据库复制到临时私有目录后由 SQLite 正常读取，不使用 immutable 忽略 WAL。队列、提交日志、依赖和全局执行证据必须为空，元数据状态必须是已同步或仅云端，已知缓存内容必须匹配同步元数据、索引、文件大小和 SHA-256。无法识别的注册库文件、活动物化状态、损坏或不匹配的缓存仍拒绝。历史无关命名空间、旧 VFS 历史备份及非注册的辅助数据须原样保留，不导入、不重放、不能视为已经迁移；如其中有本地唯一内容，先人工导出。

迁移入口带相同的 `--fallback-snapshots` 选项。默认严格流程未改变。对经过有效 Apple Development 签名但未公证的测试候选，如果严格系统评估未许可，可显式加 `--development-launch-check`，脚本先验证签名与证书，然后通过 LaunchServices 正常启动只读探针并验证实际映射二进制及其签名指纹；遇到正常系统安全批准由用户操作。不移除隔离属性、不绕过信任检查、不启动旧库业务。正常通过 Gatekeeper 的候选不需要该选项。此入口仅是一次性配置迁移，并不代表原生域、Pin、下载状态或任何未同步文件已继承；通用升级脚本仍维持其同身份、同 schema 的要求。

实际签名沙箱中也发现 `kill(pid, 0)` 对同 UID 的活跃安装者 shell 返回 EPERM。维护标记的获取、所有权检查与释放改用公开的 `proc_pidinfo` 确认真实 PID 和同一 UID；仍拒绝不同用户或不可确认的 PID，恢复仍必须证明原所有者已不存在。实际签名辅助进程验证外部活跃 shell 获取/释放、禁止活跃恢复以及不存在 PID 拒绝均成功。

### 本机最终验收结果（2026-12-25 00:42 CST）

- 原 GitHub ZIP 原样安装，正常启动失败（未签名、App Group 权限无效；本机 Rosetta 可运行 Intel 程序），不声称其直接升级或可运行。
- 同一公开 tag 源码的 ARM64 Apple Development 重建版，在独立 localhost WebDAV 创建 Cryptomator 加密库；真实 Finder 粘贴 39 字节样本，读取 SHA-256 与源一致，正常卸载。
- 旧主程序、扩展的完整备份均保留，正常系统启动探针及真实外部安装者维护锁验证成功。执行 `migrate-v0.1.1.sh --fallback-snapshots --development-launch-check`，退出码 0，导入 1 个锁定库。
- 新版 1.3.1 重新授权后，实际 File Provider 运行并在 Finder 枚举旧样本为云端占位；下载后 SHA-256 与旧版、原始样本完全一致。原库全部 4 个密文对象逐一 SHA-256 验证通过，维护标记已释放。
- 此为一次性配置迁移验收，不是原未签名二进制可运行、原生域/Pin/凭据无提示继承或所有协议皆通过的证明。
