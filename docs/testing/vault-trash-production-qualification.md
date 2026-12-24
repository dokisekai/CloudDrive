# 加密库生产命名空间与废纸篓资格验收

## 安全边界

以同一时间一个写设备为前提，正式准入必须同时满足：有效非零 vault UUID、加密库、配置协议真实资格、实际驱动支持持久操作、独立 Release 编译发布门控。旧测试 UUID 门控不能代替正式准入。测试 runner 必须使用隔离数据库/合成库，不使用用户真实保险库。应用内旧测试写操作和 fixture helper 不开放。

协议资格不是测试限制：S3 使用明确 qualifiedProtocol；FTP/FTPS、SMB、NFS 使用明确 qualifiedProtocol/cooperatingNamespace，FTPS 为显式 TLS，NFS 为 v3。Legacy Mounted 驱动不假定具备持久移动能力。WebDAV 兼容已有合法配置。已接受永久删除按同 stable ID 的 receipt 回执继续恢复，不允许因编译开关变化重新提交另一次永久删除。

## 2026-12-24 14:21 演练结果（真实服务、隔离合成库）

| 协议 | 同名 A 删除重建 B | 普通文件 | 长名文件 | 三层目录 | 重复移入/永久清理 |
|---|---|---|---|---|---|
| WebDAV | PASS | PASS | PASS | PASS | PASS |
| FTP | PASS | PASS | PASS | PASS | PASS |
| FTPS | PASS | PASS | PASS | PASS | PASS |
| SMB | PASS | PASS | PASS | PASS | PASS |
| NFS | PASS | PASS | PASS | PASS | PASS |
| S3 | PASS | PASS | PASS | PASS | PASS |

普通/长名/目录包含移入、重复请求、重开保险库、恢复、原密文 SHA-256 清单一致。每种协议最后精确匹配 11 对象管理区基线，无原密文变化或测试 payload/record 残留。外围服务器使用随机端口、独立根和合成数据。本轮使用 Debug test-runner admission，非正式发布。

FTP 初轮暴露递归永久清理中途 dir.c9r 指针已删除而 wrapper 暂存导致严格完整列表失败（没有误删或数据丢失）。修复先按相同 stableID、parentID 等待持久删除收据，再执行完整远端列表缺失证明；重入不重复接受已持久化删除。WebDAV 和 FTP 复测通过，FTPS、SMB、NFS、S3 随后全部通过。

## 新增可选自动化入口

- `Tests/CloudDriveCoreTests/Probes/StandardProtocolTrashProbe.swift`：30 项跨协议真传输关键断言（每协议 5 项）。
- `CD_TEST_VAULT_TRASH_ONLY=1`：只运行本专项，不运行全部协议传输套件。
- `scripts/test-production-namespace-webdav.sh`：全新实际 rclone WebDAV 隔离服务。
- `CD_REQUIRE_PRODUCTION_ADMISSION=1`：额外检查 Release 正式编译定义、随机非 fixture UUID、实际驱动合格、Debug 时间线/目录移动两个开关关闭、两项生产准入通过及不合格条件拒绝。
- `CD_TEST_PREBUILT_RUNNER`：显式使用已验证来源的 runner，减少重复编译。必须记录二进制摘要与源码版本。

默认 Debug 专项（只在合成环境）：
```sh
swift build --product CloudDriveTestsRunner
./scripts/test-production-namespace-webdav.sh
CD_TEST_VAULT_TRASH_ONLY=1 CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=1 \
  CLOUDDRIVE_TEST_DIRECTORY_MOVE=1 CD_TEST_SANDBOX=1 \
  ./scripts/test-storage-protocols.sh ftp
```

独立 Release 候选正式准入专项（不安装主程序）：
```sh
CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION=0 \
  CLOUDDRIVE_BUILD_PRODUCTION_VAULT_TRASH=1 \
  swift build -c release --product CloudDriveTestsRunner -Xswiftc -enable-testing
# 以下 runner 绝对路径按当前 SwiftPM 构建布局填写。
CD_REQUIRE_PRODUCTION_ADMISSION=1 CD_TEST_PREBUILT_RUNNER="$RELEASE_RUNNER" \
  ./scripts/test-production-namespace-webdav.sh
CD_REQUIRE_PRODUCTION_ADMISSION=1 CD_TEST_VAULT_TRASH_ONLY=1 \
  CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=0 CLOUDDRIVE_TEST_DIRECTORY_MOVE=0 \
  CD_TEST_SANDBOX=1 CD_TEST_PREBUILT_RUNNER="$RELEASE_RUNNER" \
  ./scripts/test-storage-protocols.sh ftp
# 依次替换 ftp 为 ftps、smb、nfs、s3
```

## 2026-12-24 14:34 正式 Release 候选结果

实际 Release 优化编译成功；独立产物 SHA-256 `0c571ffcc1a4887c75e83e570d39c0420cd11e6ffbbf9dd7b232de6cae8a1452`。在关闭两个 Debug 接受标志、使用全新非 fixture UUID 时，WebDAV、FTP、FTPS、SMB、NFS、S3 各自实际输出 `PRODUCTION ADMISSION PASS`，五项传输关键断言与精确 11 密文管理区基线全部通过，六协议共 6 项正式准入 + 30 项传输断言，零失败。每协议独立随机端口、合成根和签名 sandbox（WebDAV 使用独立真实回环服务）。本轮没有安装正式应用，没有操作任何用户真实库。

主线阶段提交 78e4d6ff 的全量验证于 14:35 结束，23 个门禁 exit=0：默认 184/184、持久时间线 187/187、File Provider 8/8 及其他核心/证据专项，真实协议、WebDAV 移动及目录移动均通过。以上主线结果不替代最终候选自身全量。

正式发布须等待最终 Release 核心回归及新候选隔离 Finder 验收完成。当前正式发布默认门控仍关闭。

## 2026-12-24 14:46 最终优化版本自动回归

两项边界修复：WebDAV 已实际收到的 HTTP 412 不能被后续取消抹掉（未收到确定回执的取消仍需证明）；File Provider 旧 WebDAV 目录时间戳兼容分支的源码断言限定 WebDAV。修复后的 Release runner SHA-256 `01ebe858e2bf996046176943d253de02c2ce4611ed9151038792ff2c7596992f`，两个专项连续三轮通过，最终 Release `--all` 184 个套件零失败，实际 WebDAV 正式资格五项重新验证全部通过。对应报告：`.build/production-final-fixed-validation-1224.log`、`.build/production-final-release-all-v2-1224.log`。

## 2026-12-24 14:46–14:56 新版真实 Finder 验收

独立签名 Universal 候选，实际启动 `/Applications/CloudDrive.app` 及其 File Provider 扩展。编译只含精确隔离 fixture 定义，不包含 production 定义；经系统正常用户授权后启动。不操作业务保险库。

使用唯一新建合成目录 `CD-production-final-1446`，包含普通文本与两层嵌套目录/第二文本。通过 Finder ⌘C/⌘V 上传，⌘Delete 移入废纸篓、⌘Z 恢复、重复移入，逐个经用户确认后 Option-⌘Delete 仅永久清理该样本。WebDAV、NFS、S3 三协议全部真实成功：

- 上传后原生 File Provider 显示 isUploaded=1；进废纸篓为 NSFileProviderTrashContainerItemIdentifier；撤销恢复根容器且目录及两个文件 stable ID 不变，两个文件逐字节比较相同。
- WebDAV 恢复时 206/206 密文完全一致；永久清理后原 198/198 密文完全一致、无新增/缺失/修改。
- S3 恢复时原 1024/1024 密文一致；最终原 1016/1016 密文未变，仅新增预期管理区 11 个对象；无样本残留。
- NFS 恢复时原 631/631 密文清单保持一致；最终从上传清单移除本轮 8 个样本密文、新增 11 个管理区对象，确认原目录及废纸篓均无样本。
- 证据 `.build/finder-production-final-1224/`，包含物理哈希清单、File Provider 原生标识、撤销后内容比对、授权清理证明。

FTP/SMB：复制合成样本后，旧本机 FTP/SMB fixture 服务实际离线，FTP 根创建回报目标加密库尚未解锁，子任务持续等待并保留本地数据。恢复原 FTP 回环服务及正常应用重连后回到有界自动重试（精确目录创建证明待确认），原 763 个密文保持不变；此时不得将 FTP Finder 验收误报通过。旧 SMB 容器已不存在，禁止以陈旧物理快照重建同一旧挂载并冒充原服务；需独立新 fixture 补验。FTPS 核心真实 Release 资格已经通过，未单独完成本轮 GUI。正式开关在尚待 GUI 补验阶段仍关闭。

### 15:02 FTP 环境恢复及真实 Finder 补验

原本机 FTP 服务以持续会话恢复，应用只读连接重新建立并自动恢复鉴权失败队列。待精确命名空间证明的持久目录创建自动重试完成，WAL succeeded，原三层目录和两个文本的系统 isUploaded=1。真实 CmdDelete -> Trash、CmdZ -> original parent，stable ID 不变、两个明文 cmp 一致；撤销后原 772/772 密文一致，仅新增 11 管理区对象、无删除/修改。旧基线的 763/763 密文均保留；另一个已有测试上传回执自行恢复新增一个原有测试文件（非本轮样本）。此处仅待明确许可的本轮样本永久清理。

### 15:08 SMB 与 FTPS 全新隔离服务

旧 SMB 测试容器消失；不覆盖旧库、不复用陈旧快照，新建独立回环 SMB 服务与新保险库 CD-Live-SMB-Final-1224。FTPS 独立新建回环真实服务、短期合成证书，仅使用连接专属 CA PEM 继续校验服务器证书和主机名，不修改 macOS 全局信任；新建 CD-Live-FTPS-Final-1224。两者应用内真实连接资格验证通过、正常创建和挂载。精确两 UUID 新增到 Release fixture-only 允许名单（共13个），生产门控保持 OFF。明确允许名单回归 7 个运行组合和编译 manifest 通过。等待完成新签名候选包，按同样原生 Finder 操作验收。正式默认准入不能用空库已挂载代替实际废纸篓证明。

### 15:29 新 SMB/FTPS 实机资格通过

第二个精确隔离候选包完成签名及双架构验证，经用户正常打开。两个全新独立服务的初始密文基线各 1 个；实际 Finder 复制三层目录/两文本后，各 9 个密文、目录及后代系统 isUploaded=1。两次移入废纸篓、菜单撤销明确同一对象、稳定 ID 及父容器恢复，原文本逐字节一致；各自恢复后原 9 个密文完全一致并额外 11 个管理区。用户于 15:28 对显示中的最终两项不可撤销确认框明确授权，逐项原生永久删除后，两个正常目录及废纸篓均无本轮样本；每库最终 12 密文，原始 1 个完整保留、仅 11 个管理区，且无本轮样本对象。实机主线已覆盖全部六种协议；旧 FTP 本轮最后永久清理及旧 SMB 离线样本单独处理，不应误报其清理完成。

菜单栏只采用实际 AppKit SF Symbols 矢量系统符号（icloud、lock.icloud、arrow.triangle.2.circlepath.icloud、clock.arrow.circlepath、exclamationmark.icloud，旧系统回退；16 pt regular 模板），不重绘 Finder 状态。应用使用用户当前新版 AppIcon/Logo，侧栏品牌区接入 Logo；旧测试候选图标主体 821/1024 px，新版 936/1024 px，所有尺寸资源来自用户最新工作树。

安全升级说明：已启用管理区/废纸篓的保险库必须使用支持该命名空间的兼容版本；不应将关闭生产门控的测试产物安装到已激活生产管理区的正常库，不能用旧版本永久删除来处理已有回收记录。正式准入继续要求明确验证的加密协议及实际 driver；既有持久删除收据恢复不依赖新准入。

### 15:40 六协议正式实机永久清理资格闭环

用户 15:39 手动确认 FTP 当前单项删除，原生废纸篓空、测试目录正常路径及 .Trash 路径同时不存在，真实物理密文 775，其中原 763/763 完全相同，新增 11 个管理区和之前独立恢复的既有 1 个旧测试文件；0 删除、0 修改、0 重复指针。FTP 同名合成目录无残留。全部六种协议均完成真实 Finder 上传、原生移入、撤销恢复及永久清理验证；原旧 SMB 离线库另有待上传的同名合成样本，不属新 SMB 的正式资格验收，不能强制清理旧离线数据或影响其他队列。

最终独立正式候选 Universal Release 已成功编译、完整签名、签名证书有效性与身份连续性检验；真实 Xcode 日志 108 条生产编译标志、0 条 fixture 标志；应用和 File Provider 扩展两架构均通过。包已包含最新版本图标和原生 SF Symbols，App/appex 的 AppIcon.icns 哈希相同，来源为最新 AppIcon 资产。生产开关默认只在 Release、非隔离 fixture 模式编译启用，实际运行仍需符合加密、有效身份、合格配置和真实驱动等条件。正式包必须正常安装/用户授权启动，禁止绕过 Gatekeeper。

### 15:42 正式安装与真实主程序/扩展启动验收

用户正常打开开发签名正式版本后，10 个 File Provider 扩展进程与主应用实际从 /Applications/CloudDrive.app 运行，主程序与已验证正式产物一致（SHA-256 869b93df6cc6eeec7619c75335a9f74be213514bfd27f647a2047701641f38db）。应用界面真实显示新版品牌 Logo、10 个原有挂载均显示已挂载（不等同每个旧测试服务均在线；旧 SMB 依然独立离线遗留）。真实 Finder 打开既有 WebDAV 合成目录，精确样本上传确认、原生菜单包含废纸篓/移除下载/保留下载；File Provider 实际返回 trash.recoverable=1、retention.allowed=1。样本由上级保留策略继承（Effective Content Policy=3，直接 isKeepDownloaded=0），未做多余业务写入或改变保留策略。两个新 SMB/FTPS 合成根检查 isUploaded=1；六协议完整真实写操作证据见前述，正式版本轮只做启动与只读烟测，不重复运行全量或修改业务文件。
