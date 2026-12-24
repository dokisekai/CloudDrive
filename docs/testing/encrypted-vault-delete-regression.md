# 加密库删除专项回归（可选）

## 运行方式

默认不执行删除专项入口，也不要求每次编译都运行完整回归。需专项验收时：

```bash
./scripts/test.sh --vault-delete-only
```

日常修改只选相关分组，可组合：

```bash
./scripts/test.sh --vault-delete-only --vault-delete-group=crud
./scripts/test.sh --vault-delete-only --vault-delete-group=identity --vault-delete-group=directory
./scripts/test.sh --vault-delete-only --vault-delete-group=selection
./scripts/test.sh --vault-delete-only --vault-delete-group=recovery
./scripts/test.sh --vault-delete-only --vault-delete-group=presentation
```

入口文件：`Tests/CloudDriveCoreTests/Deletion/VaultDeleteOperationRegression.swift`。它复用已有的专门回归用例，不重复构建新的同步引擎。测试数据和数据库由 TestsRunner 在隔离目录内创建，不使用用户保险库或真实网盘凭据。自动化结果不能代替 Finder 实机验收。

## 删除规则

默认同一时间只有一个设备写入，其他设备可读。逻辑操作层负责接受与验证稳定身份、父目录、版本、代际、串行化和持久意图。底层只使用读取/列表、基本删除等能力，并回读确认；不要求网盘实现锁、原子移动或条件删除。发现远端新版本、未知子项、无法证明身份或回执不明确时，不盲删、保留意图和错误证据。

## 默认模式：冷目录、部分索引与物理证明

默认模式故障复现（2026-12-24，NFS 实际挂载）：原 216 项操作矩阵中 210 项确认，6 项目录删除进入待核验。已有文件及两处目录入口正确删除，但仍有 38 个预期删除的密文对象存在。独立 NFS 服务器复现了同一种错误：只枚举根目录、未枚举子目录时，旧队列仅依据本地 `sync_metadata` 接受删除；遇到快照中没有记录的密文对象后安全中止。完整索引的六组嵌套目录则正常删除。不能把 Finder 图标消失当作远端成功。

修复在普通条件写协议的已同步目录删除入口执行，沿用现有命名空间租约，不启用实验时间线。先按 Cryptomator 官方布局读取、核验指针身份、目录备份、完整物理成员与文件强版本，并补齐本地索引；证据一致后才接受删除、写入队列及隐藏本地对象。新发现的文件可建立当前版本证明；已有版本不能被较新的观察结果覆盖。未知物理对象、身份或版本冲突、无法读取完整树时，拒绝本次删除并保留可见对象和远端数据。未完成上传或移动仍使用原有的取消、依赖与核验规则。此证明针对单写入客户端，不承诺对非协作外部并发写入提供跨服务器原子事务。

新增真实协议专项位于 `Tests/CloudDriveCoreTests/Probes/StandardProtocolVFSProbe.swift`，由 `./scripts/test-storage-protocols.sh all` 执行：

- 完全冷目录、部分索引、未浏览过的深层子目录：所有密文文件、指针和内容目录精确消失。
- NFS 六个独立的多层目录连续删除：真实物理路径及队列均完成。
- 未知物理对象、已知子文件版本变化：整个删除在接受前拒绝，根目录与其他文件保持不变。

用独立 NFS 服务器取得修复前失败、修复后同一用例通过的对照记录。原安装 build 42 的 6 条历史待核验任务保留证据；不以新观察到的文件冒充旧删除授权，不自动重投。build 43 的真实挂载 216/216、NFS 独立原生 Finder 混选复制/移动/删除和冷下载均已通过，见[本次完整报告](../archive/acceptance/build43-six-protocol-cold-directory-acceptance.md)。专项通过不等于正式交付。

## 自动化专项分组

| 分组 | 覆盖范围 | 主要已有测试 |
| --- | --- | --- |
| crud | CRUD-only 后端、无版本单写删除、已观察版本改变不发 DELETE、空目录 vs 非空目录 | StorageClientDefaultsConditionalWriteRegression |
| identity | 原代际未发送取消、已发送先核实、内容修改代际、同名新旧身份、同槽顺序、重复回执、独立对象并发、已验证普通文件冲突占位恢复与日志重放 | WALNamespaceDependencyRegression、QueueIdentityHandoffRegression、QueueTimelinePropertyRegression |
| directory | 格式 8 指针与内容目录、长名边车、整树快照；单层/多层/空目录、未知项、版本变化、响应丢失、多个独立分支、重复回放 | SettledDirectoryFormatProofRegression、SettledDirectorySnapshotRegression、VaultDirectoryStructureRegression |
| selection | 单文件、单文件夹、同级多文件、同级多文件夹、文件夹/文件混选、多层级混选；真实 Cryptomator 格式、通用 CRUD、精确物理范围、未选对象不变 | SingleWriterDeleteSelectionFormatRegression（SettledDirectoryFormatProofRegression.swift） |
| recovery | 长名内容/边车中断恢复、墓碑、删除回执/WAL、未确认状态不重发盲删 | ShortenedDeleteJournalRegression、DeletionProofRecoveryRegression、DeleteTombstoneWALRegression |
| presentation | 持久化待核验/冲突、失败状态、重启后以权威 WAL 状态覆盖旧队列镜像、禁止直接重发或忽略删除 | DeletionProofActivityRegression、SyncActivityRegression、FileProviderPresentationRegression |

历史兼容型专项 `--settled-delete-owner-only`、`--delete-tombstone-wal-only`、`--settled-directory-format-proof-only`、`--settled-directory-snapshot-only`、`--shortened-delete-journal-only`、`--delete-proof-only`、`--wal-namespace-dependencies-only` 保留；前者涉及旧版条件写行为，需按通用单写规则逐项迁移后方可声明历史套件全绿。不得为适应旧断言而重新强制网盘支持非通用操作。

## Finder 实机验收清单（仅专用测试库）

所有删除从 Finder 原生选择、移到废纸篓/删除发起，不通过应用内删除、数据库直删或远端直接删除。测试先使用 WebDAV，每次使用小样本。故障注入只能影响明确隔离的合成数据，禁止干预业务数据。

| ID | 场景 | 预期检查 |
| --- | --- | --- |
| D01 | 单个普通文件 | Finder 消失，服务器密文消失，稳定身份退休，队列空 |
| D02 | 单个长名称文件 | 内容密文、名称边车、空包装全部清理 |
| D03 | 单个空文件夹 | 指针、目录备份、内容目录、包装清理 |
| D04 | 单个非空文件夹 | 所有子文件和入口清理；未选项不变 |
| D05 | 多个同级文件 | 一次多选，逐对象确认；不误删旁边文件 |
| D06 | 多个同级文件夹 | 空与非空目录混选，分别确认所有成员 |
| D07 | 文件和文件夹混选 | 选中项清理，未选项版本/身份/内容不变 |
| D08 | 多层递归及空子目录 | 完整快照，最深层先清理，各层指针正确处理 |
| D09 | 单个未发送创建 | 原创建代际取消，零无谓上传及删除请求 |
| D10 | 单个在途上传 | 已发送代际确认或核验，随后删除 |
| D11 | 已存在文件未发送修改 | 取消确切修改代际，按原确认版本删除 |
| D12 | 混合已同步、在途、未发送的目录 | 整树意图持久化，未发送项取消，其余依序清理 |
| D13 | 整棵未发送新目录及文件 | 取消所有精确未创建代际，零远端写操作 |
| D14 | 已同步文件断网删除 | 本地意图保留，恢复网络后自动完成 |
| D15 | 已同步目录断网删除 | 断网阶段原云端成员仍在，恢复后整树确认 |
| D16 | 递归删除中途网络中断 | 观察到一部分物理删除，恢复后不重复误删，不复活 |
| D17 | 删除过程中应用重启 | 持久意图原身份恢复，最终正确确认 |
| D18 | FileProvider 工作进程重启/异常退出 | 独立测试域，持久意图续跑，终态无复活 |
| D19 | 普通文件立即同名重建 | 新旧稳定身份不同，旧删除先于新上传，新内容不误删 |
| D20 | 长名文件立即同名重建 | 新长名包装和内容正确，旧身份退休 |
| D21 | 同名目录立即重建 | 新目录 UUID 和叶对象独立，旧树消失 |
| D22 | 已观察远端版本变更 | 不盲删；普通文件在明确尚未执行且新版本可核验时取消确切旧意图，恢复云端占位；其他不确定或部分删除场景保持暂停 |
| D23 | 远端拒绝删除/权限恢复 | 原云端文件保留，任务持久化，权限恢复后自动补删 |
| D24 | 远端结果不明或读取失败 | 未确认不伪成功、不重复盲删、保留核验证据 |
| D25 | 异常与错误展示 | 待删除/重试/冲突可见；可恢复冲突由后台通知并在 Finder 重新枚举，用户可在 Finder 再次删除 |
| D26 | 保留库根、配置、密钥及未选文件 | 完整性不变，保护对象不被删除 |
| D27 | 历史异常目录备份、未知成员 | 无法证明所有权则拒绝；不使用原始路径暴力清理 |

## 完成标准

对每个已接受任务核对：Finder 状态、持久队列/WAL/权威意图、稳定身份、真实云端物理路径及已保留对象。删除成功必须有确切不存在的确认；失败必须保留未完成状态和安全证据。专项以实际运行时的 PASS/FAIL 为准，未运行或无法证明的场景不填 PASS。

本次（2026-12-23）实机已覆盖 D01–D17、D19–D25 的正常/主要故障路径，以及 D26 保留对照项。D22/D25 普通文件冲突已进行签名部署后的 Finder 实机验收：旧删除及 WAL 均 cancelled，旧身份退休；新版本以独立云端占位身份重新显示为「尚未下载」，物理密文哈希未变；再次通过 Finder 删除后，新删除 confirmed、WAL succeeded，密文不存在，旁边文件保留。冲突恢复专项身份组和中断日志重放通过。系统通知实际横幅未单独确认；目录、长名称及不确定/部分删除冲突仍保持安全暂停。D18 工作进程异常重启及 D27 单个历史损坏备份仍须单独核实，不混同正常删除成果。

本次专项入口实际执行结果：CRUD、身份、目录、恢复、展示五组均通过。恢复组的旧入口静态断言已更新至统一加密库入口，墓碑/WAL 检查 147 项通过。未执行无关的全量项目回归。

### 2026-12-23 最终复测补充

- 单写、多读；版本标识可用时核验已接受版本，不因驱动宣称条件写就跳过核验；已知版本无法核实不得盲删。基础删除后再次读取确认不存在，不要求网盘锁或条件删除。CRUD 专项 33 项通过，新增反例覆盖声明支持条件写但实际忽略 DELETE 条件的后端。
- WebDAV Depth 0 与 Depth 1 元数据请求显式绕过本地缓存、要求代理重新验证；定向 WebDAV 回归通过。测试服务直接修改底层内容时必须刷新其内部目录缓存，否则客户端看到的仍是旧版本，不能将该测试认定为真实版本冲突。该约束属于服务端，客户端不能保证同时写入或不正确元数据的原子性。
- 17:47 签名部署后新建独立测试样本，模拟新云端密文并刷新测试服务缓存；真实 Finder 首次删除后旧 WAL/意图 cancelled、云端新内容哈希未变、独立稳定身份以未下载占位恢复。实际 FileProvider 按需下载后 59 字节明文与新版本逐字节一致，随后 Finder 再次删除 confirmed/WAL succeeded，密文不存在。未选测试文件保留。

### 18:20 异常边界专项复测

- D18：在同一测试域真实 Finder 删除任务处于 sending 时，分别两次异常退出精确识别的 FileProvider 工作进程，原云端数据仍在。修复仅允许原加密库拥有者恢复，确认原版本后续删，防止无对应 VFS 的共享消费者推迟恢复；18:20 签名部署后两项原事务 confirmed/WAL succeeded、密文均不存在。恢复专项包含同版本续删、已不存在只读完成、变更版本保留、无对应库的宿主不可抢占等断言，147 项墓碑检查仍通过。
- D27：对隔离合成目录的备份注入可逆损坏，实际 Finder 删除后所有三个物理成员保持原测试哈希，未发送任何物理 DELETE。恢复原真实备份后自动续删完成，三个成员均不存在。既存历史损坏目录若没有可认证备份仍必须安全拒绝，不应宣称通用自动修复。
- 长名与整目录版本冲突：实机确认修改后的内容密文、长名名称边车、目录入口和全部子成员哈希不变；原删除意图仍待处理，不宣称自动恢复 Finder。正常单写目录使用最新子树快照的进一步简化属于后续设计决策。

### 18:39 单写目录删除主线（新版）

普通 WebDAV 明确递归删除不再要求网络预检或冻结历史版本；本地持久化已有稳定身份和删除意图后先返回 Finder。已有本地身份清单仍用于写入隔离、防复活和终态清理，不能冒充云端完整快照；待传输、移动及独立隐藏所有者的旧兼容路径继续保留原顺序保护。后台逐层枚举当前 Cryptomator 实际物理成员，认证名称、目录指针及存在的 ID 备份；每次只 journal 一层直接成员与当前执行进度，普通文件不要求 ETag，也不下载内容。先处理子成员，最后清理父指针和空物理目录；已发出但未确认的动作可使用当时可用的版本标识核验，已完成记录随清理回收。非递归请求不得扩大为遍历删除。

2026-12-23 18:38 签名部署后真实 Finder 多选 A/B，在隔离服务暂停期间立即从 Finder 消失；精确两个根删除意图已持久化，物理数据全部在。恢复网络：两个事务 confirmed/WAL succeeded，25 个选中物理位置不存在，8 个已知对象身份退休；模拟已更新的子文件、嵌套、多层空目录、长名称均正常清理，未选 keep 文件哈希不变。目录专项通过，单层遍历、未缓存云端成员、无 ETag 普通内容、禁止下载普通文件内容均有独立断言。该小样本不代表成千上万本地身份的回调时间已压测。

### 2026-12-23：WebDAV 新主线真实成功回执

- 保留本地持久化删除受理、Cryptomator 后台递归遍历与断点续删。已启用连续文件槽位试验的 WebDAV 加密库中，File Provider 请求异步等待其稳定身份对应的确切删除 WAL（已确认才回调成功，25 秒请求等待上限；失败或取消不撤销持久任务）。重试按同一稳定标识复用删除回执，不将已隐藏项目误判为远端不存在。未启用新主线的旧兼容目录路径未改变。
- `swift run CloudDriveTestsRunner --vault-delete-only --vault-delete-group=recovery` 通过：待决回执不得成功、无关身份不得匹配、冲突受阻及同一回执终态，原 147 项墓碑检查通过。标准签名构建部署成功，实机 Finder 测试仍约一秒内移除本地展示。
- 单文件离线删除：远端任务为 committed/committed、未尝试；网络恢复后同一任务 confirmed/succeeded、密文已不存在，完成回调前审计事件在恢复后出现。
- 多层目录部分删除：首个密文已删除、另一个及父入口仍存在时暂停隔离 WebDAV；恢复后同一根任务 confirmed/succeeded、相关 11 个密文位置（含前述单文件）全部不存在，未选对照 SHA-256 不变；完成回调前审计发生在恢复之后。
- 再建独立小样本，中途删除一个叶子后暂停网络并退出该 WebDAV 测试域的扩展进程，自动恢复网络；新扩展进程继续原根删除操作，最终 10 个关联物理位置全部不存在，未选对照哈希不变，访达只剩未选文件。没有新建重复根删除任务。
- 未执行全量回归、超大目录压力测试；未单独实测 25 秒请求超时后的系统重试回调分支。

### 2026-12-23：删除失败后的 File Provider 错误解除

- 新主线请求超时/可恢复错误时，只返回本次请求的真实错误，不撤销已经持久化的删除任务。按 vault、operation ID、稳定 ID、错误码记录可恢复错误通知；仅在原任务确认完成（或已验证的旧冲突取消恢复）后，以 `signalErrorResolved` 唤醒该域的系统同步并刷新枚举。通知发送失败保留待发记录，成功仅清除对应 token；不会再次调用已经完成的请求回调。
- 恢复专项回归通过，包括待决及阻塞任务不错误解除、重建同步服务后持久通知、发送失败再试及成功后不重复发送。
- 签名部署后实际 Finder 单文件断网约 44 秒：约 1 秒本地消失；25 秒后日志确认 `serverUnreachable`，此时密文仍存在、原删除任务未完成。恢复网络后同一任务 `confirmed/succeeded`，实际密文不存在，系统 `signalErrorResolved` 成功。
- 递归目录在第一个叶子密文删除后断网约 44 秒：首叶已删、剩余叶与父入口仍存在，Finder 无复活；25 秒回调网络错误，复网后原根操作 `confirmed/succeeded`，`signalErrorResolved` 成功。两次累计 11 个实际物理位置全部清空，未选对照 SHA-256 不变，Finder 仅保留对照文件。
- 系统错误解除状态在此次长断网前后验证；认证拒绝/持续损坏分类保留既有安全暂停机制。本次未单独实机验证每一种永久错误、超时后再强制退出进程组合及超大目录全量压力。

### 2026-12-23：删除组合边界与重启兼容复验（WebDAV 实机）

- **删除一半、超时后扩展重启并复网**：实际 Finder 触发，观察到部分密文仍存在；扩展进程发生更换，原根任务续跑、confirmed/succeeded，网络恢复后约 3.5 秒发出错误解除通知。短暂网络失败仅对新单写目录证明任务缩短核验等待，结构异常仍保留较保守的 300 秒重试间隔。
- **远端拒绝后恢复权限**：隔离测试目录拒绝 DELETE（HTTP 405），原密文保留，恢复原权限后同一任务自动完成并解除错误；未选样本哈希一致。未单独注入 HTTP 401 认证失败。
- **目录结构异常**：实测首叶已删、剩余叶保留，结构读取 412 归类为结构无法认证，Finder 请求报 `cannotSynchronize`，应用明确显示剩余云端文件保留。恢复原始目录备份后同一任务 confirmed/succeeded，20:28:57 核验所有选中密文路径不存在，未选文件哈希不变。
- **同名文件/目录重建**：实测旧任务超时后重建，旧树和新目录/文件的云端身份独立，旧任务先清理、新任务确认、新内容可读。发现在线枚举曾沿用旧同名路径缓存 UUID、错误退休新目录展示（云端新对象仍在）；现在线普通/长名目录枚举总是读取当前 `dir.c9r` 指针，读取不确定时不得将缺项当作确定删除。两个独立格式实例的目录缓存回归通过。签名新版部署后，早前消失的同名目录及新文件重新在 Finder 出现，文件内容正常。
- **重启后的旧 Finder 目录时间戳**：实际旧版本 `unverified:` 导致请求反复拒绝；对于启用单写 WebDAV 主线的已同步目录，仅放行仍解析到确切当前稳定身份的旧目录时间戳版本，目录真实 UUID 及删除所有权仍由后续加密层验证。普通文件版本与退役身份保护不变。20:31 签名新版部署，原 Finder 删除自动获准并 confirmed/succeeded，5 个物理位置被清理。随后实际同名新目录和小文件创建成功；延时复查新稳定 ID 未退休、上传已确认、实际新指针和密文存在、旧叶不存在、未选哈希不变，Finder 仍正常展示并读取新内容。
- 本次仅运行有针对性的目录/恢复专项与上述实际小样本组合，并未运行全量回归、万级压力、所有第三方网盘或单独认证 401 注入。专项回归保留为可选入口。


### 2026-12-23 21:09：六类基础选择专项复验

六组样本（31 个逻辑身份，均已确认上传）在隔离 CD-Live-WebDAV 库分别从原生 Finder 发起删除。单文件、单非空目录、两个同级文件、空/非空双目录、文件与空目录混选、文件与多层目录树混选（含空子目录）全部通过。每组即时只剩未选 `keep.txt`；核对原稳定标识退休、各选中根删除 confirmed/succeeded、密文和内容目录清理、3 个空目录内容桶全部不存在；再次延时校验旧对象仍未在 Finder 出现，未选稳定身份与密文哈希不变。

补齐可选自动化 `selection` 分组，并将目录身份跨进程缓存专项、Finder 显示与回调断言纳入完整删除分组。实机可重复步骤由 `scripts/test-finder-delete-matrix.py` 固化，脚本只创建一次性合成小样本和只读校验，**不代替 Finder 发起删除**。参数约束只接受隔离 CD-Live-WebDAV 挂载和已知 loopback 测试后端。签名只读诊断助手使用现有 `scripts/live-fixture-queue-proof.swift`，需具备与测试版应用相同的 App Group 读取授权，按已有测试签名流程构建；不使用任意生产 vault。

```bash
# 使用新的 run 和 state；BACKING 为隔离 WebDAV 测试服务的实际密文根。
RUN=CD-concurrent-delete-six-unique-id
STATE=/private/tmp/delete-six-unique-id.json
python3 scripts/test-finder-delete-matrix.py prepare --run "$RUN" --state "$STATE" --backing "$BACKING"
# 等待已确认上传，核对 31 个身份和所有真实密文后才进行删除。
python3 scripts/test-finder-delete-matrix.py baseline --run "$RUN" --state "$STATE" --backing "$BACKING" --queue-proof "$SIGNED_READONLY_HELPER"
# 进入该样本目录，按脚本 CASES 明确选中目标（不选 keep.txt），分别在 Finder 删除。
python3 scripts/test-finder-delete-matrix.py verify --run "$RUN" --state "$STATE" --backing "$BACKING" --queue-proof "$SIGNED_READONLY_HELPER"
# 等待一轮在线刷新后重复 verify，验证无复活。
```

`verify --completed 01-single-file ...` 可单独核对已完成场景；最终需不带该参数，检查所有六组，包括空目录物理桶。该验收不是万级压力测试或全协议验证。

最终完整专项（21:12）：`swift run CloudDriveTestsRunner --vault-delete-only` 退出 0，crud / identity / directory / selection / recovery / presentation 六组全部通过；selection 六类分别核对 1、5、4、9、5、22 个精确物理成员，未选对象不变。诊断辅助脚本独立回归和 `git diff --check` 同时通过，最新签名安装验证通过。
