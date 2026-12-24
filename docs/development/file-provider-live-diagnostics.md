# 访达实机验收与故障定位手册

适用：CloudDrive 的 macOS File Provider、Cryptomator Format 8、统一标准存储驱动。只在独立 CD-Live-* 测试保险库中运行写入验收；正式库仅在用户明确指定文件时进行只读诊断。日志采用英文。

## 为什么这次排查更快

以前只看 Finder 图标、应用活动日志和本地路径，无法判断文件是否真正提交。Finder 会先显示用户的本地移动、改名和复制；云朵感叹号则可能来自 macOS fileproviderd，应用界面未必能看到。现在分四层收证：

1. **系统层**：`fileproviderctl evaluate "<明确选中的文件路径>"`，查看 isUploaded、isUploading、uploadingError、稳定 itemIdentifier 和 parentItemIdentifier；-2009 是系统拒绝所据版本，不一定等于远端文件损坏。不要用图标或“本地文件存在”替代结果。
2. **应用层**：在明确指定的测试库内查对应 stable ID 的 VFS identity、原/目标路径、同步状态、操作 ID、条件版本、持久 WAL 确认回执。必要时使用应用自身的只读诊断入口或在同签名团队、同 App Group 权限的测试诊断程序中以 SQLITE_OPEN_READONLY 打开数据库；不用 SQL 修改/清队列、不要读取无关正式库。
3. **真实远端层**：SDK 或测试服务物理目录核对加密路径、每份密文 SHA-256、dir.c9r 指针唯一性和操作前后数量。不能只证明后代密文存在：目录移动/改名还必须证明原目录入口消失、目标入口含原目录 ID，Finder **目录本身**的上传确认成功。
4. **重新读取层**：由 Finder 原生“移除下载”释放已确认的测试文件，先检查 stat.st_blocks 为 0，再读取比较 SHA-256。不能在检查块数前先打开文件。系统缓存和旧缓存命中需另作区分；不要清除未确认上传或正式库数据。

## 一键只读诊断

```sh
python3 scripts/diagnose-fileprovider-item.py "$HOME/Library/CloudStorage/CloudDrive-CD-Live-WebDAV/测试文件"
python3 scripts/diagnose-fileprovider-item.py --wait 30 "$HOME/Library/CloudStorage/CloudDrive-CD-Live-WebDAV/测试文件"
python3 scripts/test-fileprovider-diagnostics.py
```

返回 JSON 及状态码：0 表示所选项目全部由系统确认上传且无上传错误，1 表示未确认/冲突/诊断失败。它不会重试上传、打开文件内容、修改缓存或数据库。系统确认仍需远端证明。macOS 版本差异可能不再输出这些字段，未知状态必须当未知而不是成功。系统政策限制时使用 Finder 实际原生操作；不能伪造权限、关闭沙箱或信任验证。

## 可重复的隔离验收矩阵

先启动项目支持的本机隔离服务/建立指定 CD-Live-* 加密库，再准备唯一测试目录。FTPS 的测试证书可使用明确的连接专属受信证书，不能关闭证书验证。

```sh
RUN=CD-matrix-$(date +%Y%m%d-%H%M%S)
python3 scripts/test-finder-live-matrix.py prepare --protocol WebDAV --run "$RUN" --manifest "/tmp/$RUN-WebDAV.json" --allow-write
python3 scripts/test-finder-live-matrix.py source --protocol WebDAV --run "$RUN" --manifest "/tmp/$RUN-WebDAV.json" > "/tmp/$RUN-before.json"
# Finder: copy from source to matrix-destination.
python3 scripts/test-finder-live-matrix.py copy --protocol WebDAV --run "$RUN" --manifest "/tmp/$RUN-WebDAV.json" --baseline "/tmp/$RUN-before.json"
# Use Finder Remove Download on the confirmed copies, then verify cold read.
python3 scripts/test-finder-live-matrix.py copy --protocol WebDAV --run "$RUN" --manifest "/tmp/$RUN-WebDAV.json" --baseline "/tmp/$RUN-before.json" --cold
```

Each protocol has 13 files in three groups. Use a new run per operation; never
alter previous fixtures. The destination is matrix-destination instead of the
default ignored target. Native Finder actions remain manual. The source
baseline proves content and distinct stable IDs. Copy requires independent
copies, move preserves IDs, rename prepends renamed- to every top-level
source item (nested names unchanged), delete removes every top-level source
item but preserves the fixture scaffolds. Rename/delete require three JSON
files: --remote-before, --remote-after and --remote-plan. Independently map
the exact encrypted object changes, rename {"moves":{"d/old":"d/new"}},
delete {"removed":["d/object"]}; the verifier checks the entire inventory
matches the specified mutation and other hashes remain unchanged. An omitted
remote proof cannot pass. Cold verification records every designated file's
zero blocks before any content reading; failed pre-read checks do not hydrate.
--dry-run prints the plan and passed=false, no action.

物理测试服务器中，在密文卷根运行：

```sh
python3 scripts/inspect-cryptomator-fixture.py /path/to/CD-Live-WebDAV > /tmp/before.json
python3 scripts/inspect-cryptomator-fixture.py /path/to/CD-Live-WebDAV --compare /tmp/before.json > /tmp/after.json
```

Docker SMB/NFS 在隔离容器中对固定测试目录执行 find/stat/sha256sum；不要暴露凭据。判断：复制应有新独立目录 ID 与密文对象，原件不变；移动/重命名目录只迁移 dir.c9r 入口（长名还涉及 name.c9s），后代密文地址和版本不动。文件改名/移动改对应加密入口，原密文哈希不变。删除应确认入口、后代数据消失，原件仍存在；不能只看 Finder 消失。真实版本冲突、目标重名、断线不明回执均不得冒充成功。

## 自动化回归

- `swift run CloudDriveTestsRunner --file-provider-state-only`（设置独立 CLOUDDRIVE_TEST_SHARED_DIRECTORY）：ContentRevisionRegression、FinderReadAdmissionRegression、FinderMetadataRoutingRegression、FileProviderPresentationRegression、StableIdentifierFailClosedRegression。
- `scripts/test-storage-protocols.sh all`：真实协议连接、加密目录、上传下载、移动、删除、校验。独立测试库执行；FTPS 实机验收可单独延期。
- `CD_TEST_DIRECTORY_MOVE_ONLY=1`：StandardProtocolVFSProbe/StandardProtocolProbe 专项，保持原目录 ID、后代密文路径/版本、独立客户端可读、重名和循环拒绝。
- 真实挂载验收：记录 build、协议、测试组、开始/结束时间、操作数量、文件哈希、远端回执和失败类型。恢复测试先保留现场，验证回执，不盲重传。
- 新版构建/签名/安装前，确认没有正式库活跃传输；备份旧应用及数据库，通过完整性校验。单次 presentation anchor refresh，不循环重置域。先用同一挂载和旧失败项目复测，再建新样本。

## 已验证结果与尚待验收（build 22 / 23）

- build 22 已部署。五协议三类共 15 组真实 Finder 多选移动通过，65 份文件原密文哈希一致，目录后代密文地址不变。
- 15 组普通复制：65 份独立副本，五个远端各 13 份新增密文对象，目录指针独立、原件不变，全部从零磁盘块重新读取和校验通过。不做服务端复制优化。
- WebDAV 多选三个三层目录、六文件，从零磁盘块点击 Finder“现在下载”，全部自动下载。系统管理本地物化，不等于永久固定。
- 批量改名发现 WebDAV、S3、SMB、NFS 的某些目录存在 -2009；本地显示新名称，数据库仍为旧名称，FTP 抽样已确认。根因：目录的 unverified 时间戳版本随枚举刷新变化。build 23 将干净加密目录版本绑定稳定 ID、父 ID、名称；旧版本只有完整当前目录元数据证据且为纯移动/改名才允许，真实远端条件迁移和冲突保护不改。File Provider 状态专项已通过，正式构建和旧感叹号实机复测尚待收尾。
- 删除矩阵等改名确认后继续；FTPS 实机暂缓、废纸篓恢复与秒传暂不处理，旧异常测试回执保留。

## 对目录并发保护的后续设计（尚未实现）

Finder 的多选并不等于一个可见的服务端批事务；复制可能被系统拆成目录创建和逐个文件写入请求，不能假装知道整个多选批次开始/结束。File Provider 的 capabilities 可提示暂时不可操作，但界面灰掉不是事务锁。后端仍须以同一 vault 的稳定文件/目录 ID、父链和目标名称为锁作用域，所有写入口一致遵守；避免锁整个库。

- 移动/改名：源目录指针和目标名称互斥，禁止并发移动、删除或重名覆盖；子目录内容本身无需递归迁移。
- 普通复制：每次有可验证边界的创建/接受文件/远端确认由独立短期事务保护；App 自身明确掌握的递归复制可保护源快照与目标范围。不能把 Finder 零散 createItem 回调猜成可锁整树的批次。
- 正常只读和不相交目录写操作不阻塞。跨进程本地租约随进程退出释放；未知远端提交结果由持久回执核验，不重复发包。远端多客户端只能依靠协议条件写、版本及支持的服务端事务保护，不能承诺所有官方外部客户端遵守 CloudDrive 自定义锁。
- 测试矩阵：祖先/后代重叠、同名目标、独立同级并发、取消、异常与进程退出、不同 vault 同名无交叉；不允许误成功或永久锁定。严格不在保险库内部引入锁文件或共享目录指针。

build 23 已双架构签名打包和安装。SMB、NFS 原目录2错误自动恢复至新 namespace 版本，FTP 已确认；WebDAV 新目录改名通过。原 WebDAV 历史请求仍 -2009，不能把新样本通过当成旧任务恢复。build 24 增加仅限已证实同一远端目录、同名同父的旧任务撤销确认；不触发远端写入、不跳过真正的重命名/删除保护，正在编译与复验。

## Build 26：旧图标、退役身份和变更事件的闭环

- 复现线索：build 24 在慢列表和改名提交交叉时产生了 WebDAV B/C 旧占位；build 25 的正向过期快照保护阻止了新的旧身份复活。B 的 VFS 身份确认已退役，但 macOS 仍显示零实际磁盘占用的旧项；访问该项触发 noSuchItem 后才消失。这里不能把“远端正确”当作 Finder 已收敛。
- 另一处独立缺口：旧 sync_change_log 的删除记录只有内部对象键，不足以在路径被同名新对象复用时证明上一代 Finder 外部身份；全量重枚举（尤其 workingSet）未必清理残留。原先仅在 missing 回调中排内存删除通知，重启可能丢失。
- 修复：VFS SQLite 内新增 finder_retirement_events 持久退役事件，触发器与 item_identities.current_id 退役同事务，升级时补录已退役稳定 ID；不写密文保险库、不改协议、不新增数据库服务。File Provider 使用含原变更日志游标与独立退役事件游标的 v3 anchor，兼容 v2，先单独交付确切退役事件，随后再处理普通更新。错误的历史内部键仍保持 fail-closed。系统未确认游标前可安全重复交付，不会按当前路径键删除新对象。目录对账确认退役后通知实际父容器与 workingSet。
- 专项：--file-provider-state-only 通过（事务回滚不产生事件、旧库回填、同名重建后只交付旧稳定 ID、应用进程重开后重复交付、嵌套目录无需打开旧文件即可收到删除事件）。上线后仍必须在五种隔离协议真实 Finder 验证；不能以单元测试代替实机结果。
- 诊断顺序：实际 Finder 状态 → 稳定 ID 与 VFS 当前归属 → 远端明文名/密文对象与哈希 → 退役事件游标及同步日志 → 确认真实通知；严禁直接删除或清空系统数据库、重传待确认数据来掩盖异常。

### Build 26 实机验收（2026-12-23）

- 包含 arm64/x86_64 主程序及两个正式签名扩展；已安装。升级前保存 build 25 回退包与 63 个注册库本地数据库在线快照（各库完整性检查通过）。
- WebDAV 历史旧占位 C：升级前 File Provider 显示已上传、零磁盘块，但旧稳定 ID 已在 VFS 退役；升级后未打开或删除旧占位，系统自动移除。真正新 C 内容 SHA-256 与基线一致。
- 五协议真实文件层重命名：45 项（每库九项）、65 个内容哈希、稳定 ID 全部通过；每库远端恰好九个加密入口位置变化，没有额外密文对象或旧名字。
- 五协议独立副本系统删除：每库九项、共 45 项；每库 37 个对应密文文件/目录标识对象实际消失，其他密文哈希不变。WebDAV、SMB、NFS 使用旧独立副本；S3、FTP 使用新建并确认远端实际上传的独立副本（删除后密文清单精确恢复至基线）。没有删除原件或正式库。
- 诊断经验：默认 ignore 包含 `target/`，本地排除项可呈现 `isUploaded=1` 且 `isExcludedFromSync=0`，同时有 CloudDrive 的 excluded decoration。不能把该状态当作远端上传成功。诊断脚本已识别系统标志与自定义排除标识；4 个解析回归通过。测试目录命名避开默认忽略规则，核验真实密文。
- 另两处历史任务：S3 的混合目录和 FTP 的目录1 已通过真实云端列表核对原名称、原目录 ID 和唯一指针；S3 持久记录 synced，FTP legacy pendingMove、v2 synced、没有相应未决 WAL。访达旧 -2009 仍在；保留数据，不重建库、不清任务。Build 27 正补充安全无操作确认和 NAS 通用驱动层原指针恢复，仍需真实复验。

### Build 27：旧移动状态安全恢复验收（2026-12-23）

- 旧 S3 混合目录、FTP 目录1：两者原始远端指针与稳定身份已确认；FTP legacy pendingMove 没有未决任务，真实版本保护仍保留。修复将纯改名/移动的「撤销到完全相同已确认远端命名空间」限定为无数据变更的确认，不再依赖旧版临时时间戳 token 格式，且未决队列/WAL 必须为空。FTP/SMB/NFS 公共驱动在既有外置事务锁内验证强版本、精确 dir.c9r 内容、前后访问一致性；失败保留原记录。回写后发布持久展示变更及父目录通知。没有引入新的云端库元数据或外部数据库。
- File Provider 状态回归、9/9 真实列表/旧快照回归均通过；S3、FTP、SMB、NFS 四协议实服孤立 pendingMove 恢复、错误 ID 拒绝、目录移动/重名/循环保护及子孙密文不变专项零失败。
- Build 27 双架构签名打包并安装，保留 build26 及 63 个 SQLite 本地回退快照。安装启动后两处旧目录均自动显示已上传、无 -2009、稳定身份不变，恢复前后的真实远端密文清单完全一致，无任何远端数据修改。然后分别实际改名到复验27-混合目录、复验27-目录1：每库仅迁移 1 条 dir.c9r 指针、两份子文件明文哈希相同、全量密文哈希及其他位置不变、旧名消失。
- build 27 上再执行五种协议的45个实际普通重命名（每库九项，65份明文哈希），全通过：稳定 ID 不变，每库恰好9个加密入口迁移，无新增对象，无旧名残留。
- 此次范围验收完成。仍独立保留 FTP、NFS 两条更早上传结果待核验记录；FTPS 正式应用验收、废纸篓恢复/秒传优化、复杂并发依赖队列实现均未纳入本轮，不得声称已经完成。
