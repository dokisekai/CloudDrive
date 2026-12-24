# CloudDrive 文件身份、移动事务与 Finder 一致性实施计划

日期：2026-12-23（UTC+8）。决策稿，待审阅；不等同于发布或上线许可。

## 1. 目标与本次结论

在同一个保险库中，用户可以连续移动、重命名文件和目录，最终本地和远端一致。一次操作先持久受理，再异步执行；正常操作不应等待整个网络传输，真正冲突、无法证明身份或远端结果未知时才限制相关范围。保持原有 Cryptomator 格式、独立库隔离、系统优先缓存语义和英文运行日志。不会为了完善身份而新增库内私有标记、改变目录 ID、引入额外数据库或重建同步引擎。

**文件身份基础已具备，但整体尚未闭环。** 本机受控候选源码基线为 internal integration branch `df5e2a4`（build 34），含本地待验证改动；旧版测试 Mac 应用 build 1 仍在使用。当前候选的目录往返移动、稳定身份、队列和 Finder 权限专项有通过证据；两个失败门留存，不宣布正式版可用。新队列的正式产品默认准入仍关闭，五个隔离库仅允许明确编译的预览。测试 Mac 历史 build 34、MBP 应用和当前候选源码是三个不同状态。

## 2. 身份模型：先统一术语和不变量

| 层级 | 现状/要求 |
| --- | --- |
| vaultId | 保险库隔离边界；不同库即使同名、同路径、同目录 ID 或同哈希也不能共享任务或身份。 |
| stableId | 本地逻辑对象生命周期的稳定外部 ID（Finder-facing identity）；移动、改名和同一对象内容修改时不变；真实复制、删除重建及独立对象产生新 ID。不是密码、ETag 或内容哈希。 |
| objectId / currentId | 内部当前 VFS 键。普通加密文件经典键来自加密名称；管理队列可使用独立 owner 键；路径变更或换键时应保持 stableId。 |
| directoryId | Cryptomator 目录指针内的目录 UUID，与内部加密内容地址绑定。同库移动只迁移入口和缩短名称侧文件，不搬子树密码文，不改变目录 ID。复制目录必须使用新 ID。 |
| parentId + name + remotePath | 一个位置/名称槽的地址，允许在不同时间被不同逻辑对象使用；不能等同于身份。 |
| generationId + operationId + sequence | 内容代次、不可复用操作 ID、持久顺序。旧上传/移动/删除回执仅能结算同 vault、同 stableId、同代次和确切位置的操作。 |
| ETag / SHA-256 等 | 证明远端版本或实际内容一致。两个文件内容相同不证明它们是同一个对象；没有强证据时不能自动认领同名新文件或重放未知操作。 |

身份的有效生命周期：受理并分配 → 本地可见 → 按序执行 → 远端确认 → 改名/移动保持身份或删除退役 → 明确证明出现新对象后分配新身份。退役 ID 不得再返回新对象；不能由文件名、最后一次路径、哈希、mtime 或队列状态猜测历史所有权。

## 3. 文件身份的源码审计

| 项目 | 现有实现证据 | 裁决 |
| --- | --- | --- |
| 稳定身份持久化 | `Sources/CloudDrivePersistence/Database/Repositories/ItemAliasRepository.swift`：`item_identities(stable_id PRIMARY KEY,current_id UNIQUE)`；`item_aliases` 保存内部换键关系。首次登记可沿用原键，复用位置产生 `fp_UUID`；`registerItemIdentity` 的预分配身份必须匹配已有归属。 | 基础已实现；不要强制全盘重新发 UUID。 |
| 退役与通知 | `current_id=NULL` 代表逻辑退役；SQL 触发器在同一 VFS 事务写入 `finder_retirement_events`，Finder 通过独立 revision anchor 消费。 | 已实现持久退役；必须复验事件先后及旧回执不误伤新对象。 |
| 旧库升级 | `VFSDatabase.backfillItemIdentities` 按缺失当前映射补登记；保留旧 alias，避免旧 Finder 对象被无故改 ID。 | 已实现；迁移、不完整升级和数据库重启回归必跑。 |
| 对外/内部键区别 | `resolveItemIdentifier` 优先识别稳定 ID 及退役状态；`resolveCurrentItemIdentifier` 供内部当前路径使用；`resolveLegacyIdentifier` 拒绝当前键遮蔽旧 alias 的歧义。入口 `FileProviderItemLookup` 区分两路径。 | 方向正确。需逐条确认剩余内部键/兼容别名回退和前导斜线兼容路径不会跨 owner；禁止用新路径给历史任务补造身份证明。 |
| 同库文件/目录移动 | `EncryptedVFSProvider.moveItem`：文件更换内部键时以 VFS 数据库事务记录 alias；目录保持 `dir.id`。候选将已确认普通文件 MOVE 的稳定 ID 与本次返回强版本一并落入 WAL/acceptance；不回填历史未知记录。 | 核心已实现。本轮普通文件移动后删除越过原失败，目录往返已过隔离测试；任意路径循环、冷恢复仍待完善。 |
| 新建、复制、同名重建 | `SyncService+CreateAcceptance` 持久受理预分配身份及独立 payload；`VFSDatabase+FileSlots` 使用 visible/reserved/hidden/retired owner，旧删除与新身份分离。普通 Finder 复制独立身份；旧 VFS 快捷 COPY 入口需要区分，不用它替代 Finder 验收。 | 已有基础；多选混合复制、跨保险库、连续删除重建仍必须实机验证。 |
| 队列身份与回执 | `SyncQueueItem.sourceStableId`、`sync_operations_wal.source_stable_id`、`sync_namespace_acceptances` 和明确前序边；旧任务可能没有身份，必须保留/拒绝无证据回放。 | 已有机制；已确认 MOVE 的新回执补齐了一个缺口；冷重启未知目标释放失败尚未解决。 |
| 远端身份来源 | `StorageResource` 当前只有路径、文件/目录类型、长度、时间和 ETag，没有跨协议统一的远端持久对象 ID。Cryptomator 目录可通过目录 ID 证明移动；普通文件的加密路径及 ETag 变化不能单独证明移动身份。 | **跨客户端文件移动身份尚不能声称完整**。可选远端身份能力需按协议证明；无证据时保守重建/冲突，不凭同名同哈希合并。不得改变官方保险库结构。 |
| 远端缺失对账 | `EncryptedVFSProvider` 抓取枚举基线，比对稳定身份、路径和元数据并保护未决队列/子树；但按单目录发现缺失后仍可能退役已结算对象。 | 需要确认“其它父目录稍后出现同一目录 ID”不会先退役身份；这是源码存在的风险，尚非已复现数据错误。 |
| Finder 父子事件 | `FileProviderEnumerator.enumerateChanges` 按稳定 ID 去重，排除同批仍更新的删除，但更新以 ID 字典序排序。 | 尚缺拓扑式父先子后保证。先完成同批身份归并再通知，区分真实退役和迁移，不能误伤已受理待传内容。 |

注意：本地 stableId 不等同于所有电脑共享的全局文件 ID。在不同设备首次发现目录时可借 Cryptomator 目录 ID 对齐，但对普通文件须验证后端是否能提供可信对象身份；不能跨库混同，也不能拿内容哈希当作文件生命周期 ID。

## 4. 对照开源实现（仅借鉴设计，不照搬代码）

- Nextcloud Desktop：同步日志和发现阶段使用文件身份及版本，能识别服务器端移动。参考 [同步发现源码](https://github.com/nextcloud/desktop/blob/master/src/libsync/discovery.cpp) 与 [ownCloud File ID/ETag 说明](https://github.com/owncloud/client/wiki/Etags-and-file-ids)。专用服务器文件 ID 不可视为所有标准协议都具备。
- Nextcloud [PR #10134](https://github.com/nextcloud/desktop/pull/10134)：全轮枚举合并迁移身份后再判断删除；保护在途上传；按父目录先于子项的次序报告 Finder。对应本项目：采用稳定 ID 与完整范围对账，增加父子通知顺序和重复目录负例。
- Nextcloud [PR #10135](https://github.com/nextcloud/desktop/pull/10135)、[PR #9998](https://github.com/nextcloud/desktop/pull/9998)：路径变化使旧路径的 WebDAV 锁凭证失效，祖先前缀必须有明确边界。CloudDrive 不能将某协议的路径凭证、条件版本或旧令牌带到新对象；重新核验而不是随意清锁或覆盖。
- Nextcloud [Issue #10173](https://github.com/nextcloud/desktop/issues/10173)：父目录消失但子文件尚未上传时保护原数据，明确延迟或重新关联。对应 CloudDrive 的精确父目录/子任务依赖和不可变内容快照。
- Nextcloud [Issue #10163](https://github.com/nextcloud/desktop/issues/10163)：研究远端改名如何通知仍打开文件的应用。结合 [Apple 文件协调机制](https://developer.apple.com/documentation/foundation/nsfilecoordinator) 做真实编辑器测试；不能在系统已有协调的回调中无条件重复加锁或等待云端，避免死锁。
- [Syncthing 同步说明](https://docs.syncthing.net/users/syncing.html)：索引、内容哈希、版本冲突和可靠收敛值得参考。它使用不同的 P2P 数据模型；不能把相同内容等同于身份或直接引入其完整引擎。Cryptomator 格式、标准协议适配、File Provider 原生接口保持本项目方案。

## 5. 当前验证记录（真实执行，未安装本候选）

2026-12-23 20:28，MBP 以候选代码测试并使用隔离测试根目录：

| 门 | 实际结果 | 证据 |
| --- | --- | --- |
| 新时间线 OFF，普通旧机制 | 6/7 套通过；`SettledDeleteOwner` 失败 | `.build/mbp-identity-audit-off.log` |
| 新时间线 ON，实验目录移动 |  8/9 套通过；同一个 `SettledDeleteOwner` 失败 | `.build/mbp-identity-audit-on.log` |
| `ItemAliasStore`、`StableIdentifierFailClosed` | ON/OFF 通过，含同键新 owner、数据库错误、旧 ID 退役、父目录/旧父目录映射 | 上述日志 |
| `CreateAcceptance` | ON/OFF 各 250 检查通过 | 上述日志 |
| `QueueIdentityHandoff`、`WALNamespaceDependency`、`PendingUploadRelocation` | ON/OFF 通过；ON 的 `QueueTimelineProperty` 通过 | 上述日志 |
| `DirectoryRelocationAdmission` | ON 通过，A→B→A→B→A 四次入队、旧路径复用、不可变 UUID、子文件解密内容、拒绝错 owner 和故障硬锁 | 上述 ON 日志及 `.build/mbp-directory-relocation-round5.log` |
| `MinimalNativePreview`、`FileProviderPresentation` | Round 5 通过 | `.build/mbp-directory-relocation-round5.log` |
| `VFSMutationRevision` 完整综合 | Round 5 失败：独立冷重启子进程报告 `Missing accepted target-slot MOVE`，未知删除前序释放用例没有取得应保留的操作 | 同上；原始失败保留 |
| `SettledDeleteOwner` | ON/OFF 失败：412 `Injected newer remote revision`。需区分夹具条件、前置版本冲突处理及实际删除链，未确定最深根因。 | 上述 OFF/ON 日志 |
| App 编译 | 测试程序联编通过；`test.sh` 的 App target 触发已有 SwiftUIMacros 环境降级。 | 必须再用完整 Xcode 构建同源、签名、实机启动。 |
| 安装后 Finder 全链路 | 本候选未执行。MBP 历史发行包签名失效，必须单独解决发行信任。 | 不可将本机脚本/隔离用例结果视为已安装正式版。 |

上述定向测试没有覆盖所有 192+ 套；旧门和新门都保留原始失败。日志及隔离失败记录不提交；测试数据不包含正式库。

## 6. 分阶段实施与验收门

遵循“身份先闭环，移动其次，子树并发最后”。每阶段通过才进入下一阶段，而非靠开关跳过失败。

### P0 — 文件身份能力确认与修补（当前优先）

1. 定义并复核每个写入口的 `vaultId + stableId + generation/operationId + expected revision` 归属；核对 VFS 与 sync_v2、legacy queue、WAL、Finder 可见身份的完整链条。区分完整证据、历史缺证据、同名新对象、跨库。
2. 复现 `SettledDeleteOwner` 的 412 与冷重启用例，记录错误发生在受理/条件删除/证明/回执还是测试夹具。不能改断言来通过；若远端版本确实改变，保留原数据和冲突任务。
3. 复测同一对象改名/移动、旧路径复用、同名删除重建 A→DELETE→B→DELETE→C、重复或迟到旧回执、复制独立身份、跨库、不同账号同路径、退役/未知 ID、元数据或数据库读取失败。
4. 远端移动发现：独立设备移动同一目录后先扫旧父再扫新父，以及相反次序；验证目录 ID 保持、同 ID 不重复、不退役。普通文件跨设备无法证明身份时不得错误合并或丢失未同步内容。评估 WebDAV/S3/SMB/FTP/NFS/FTPS 可选稳定资源 ID，不将 ETag 或 SHA-256 当作对象身份。
5. 设计只读一致性审计统计：重复 live stable/current ID、树父链不一致、WAL/legacy link owner 不匹配、缺失历史证明、未完成退役事件及远端重复目录 ID；准确分级，自动修复只处理证据充分状态。
6. 里程碑：两种模式身份套件全绿；冷重开真实队列无误删/误认领；每种出现的 412/未知结果正确保留并给出定位；输出逐项覆盖矩阵及验收证据。否则不开放后续。

### P1 — 同库目录任意连续移动（无子树变更）

在 P0 通过后，继承已实现的根目录重定位受理例外（有同一 stable owner、精确操作前序与 WAL twin 方允许再移动/改名）。普通文件写入、删除、目标冲突和无关祖先仍遵守原保护。

- 支持 A→B→C→D、A→B→C→A、A→B→A→B→A、连续长/短文件名转换、嵌套目录及混选多个独立根，保留一条稳定身份链。
- 目标槽已有旧预留必须证明它与当前 source predecessor 的传递依赖；不能只凭最近 MOVE-out 的目标路径等于当前路径，因为三路径循环可能有中间步骤。仍需通过 Sync 的持久因果图和 VFS 精确投影 token 校验，而非按时间猜测。
- 来源移动必须保存原目录身份、加密入口、旧/新父目录、长名 sidecar 及准确前序；不搬子文件。发送前、在途、远端已成功但回执丢失、已结算后重命名的分界分别验证。前序真正未知时暂缓危险操作；已受理的后继保持，不重放已成功写入。
- 旧版本 Finder 回调不得因 A→B→A 同路径而误接受；根据最新操作版本和稳定身份校验，不只依据目录路径/名称或普通 ETag。
- 每个案例验收最终路径、每个阶段的队列凭证、身份、远端实际加密指针、子树哈希和未重复上传。测 1、1000、10000 文件不同深度；记录耗时、网络请求和本地占用，避免容量线性重传。

### P2 — Finder 展示与远端对账

在 P0/P1 基础上，按父子关系拓扑排序同一批更新。父目录改名/移动先于子目录/文件；同一稳定身份在一次对账中不得同时被报告为新建和删掉（除非是真实退役后新 owner）。保留明确退役 outbox 与版本 anchor；失败不推进已消费位置。避免列目录前缀混淆，例如 D 与 D2。增加另一台设备操作、冷缓存访问、迟到列表、先旧后新枚举、Finder 快速重复重命名、旧图标/重复目录等测试。

需要单独验证 NSFileCoordinator/NSFilePresenter 对仍打开文件的通知和保存方式；先找准 File Provider 回调契约，禁止通用长锁或重复协调造成死锁。

### P3 — 移动、复制及上传中子树的增删改名

继承精确目录身份，允许可证明安全的前序依赖；不要求用户等待整个网络上传。子文件新内容独立快照，旧回执只结算旧代次。新增后删除未发送的任务可证明取消；已发送或未知时先核验；同名重建新身份。父目录删除必须检查正在上传的子项，不能通过远端缺失或旧 ACK 丢弃唯一数据。跨库复制重新加密并创建独立身份；不把两库当同一原子事务。多选文件/目录混选逐项跟踪，独立项能并行。

每条操作在未发送、已发送、网络中断或错误结果、新版本冲突和重启五种窗口执行，且至少一个测试证明实际并发窗口，而非事后推断。真实冲突保留明确状态，不覆盖其它客户端的内容。

### P4 — 完整验收、正式发布与性能优化

- 分别在时间线 OFF、ON 跑完整同源回归；显式纳入 `DirectoryRelocationAdmission`、队列身份、故障恢复、扫描、删除/创建等专项，任何 FAIL/SKIP/UNOBSERVED 均单列。
- 六标准协议驱动完整回归；五个精确隔离保险库实际 Finder 安装、真实多选移动/复制、深层嵌套、并发修改与断线重启。核对真实远端加密格式、对象数、稳定身份、文件 SHA-256，含冷下载；不测试真实正式库。
- 只有 SDK 编译、签名、真实运行、扩展注册及实测通过后才考虑普通库准入。MBP 的开发签名问题和免费跨机分发验收单独追踪，禁止通过降低系统安全规避。
- 最后再优化合并尚未发出且无依赖、无外部可见效果的中间移动；仍保留原受理时间线的审计。已发出或结果不明的操作永不凭最终路径跳过。不引入新内容缓存或私有云端标记。

## 7. 复现和下一步

在项目根目录进行；不需要实际保险库的身份专项如下：

```sh
./scripts/test.sh --suite ItemAliasStore,StableIdentifierFailClosed,QueueIdentityHandoff,WALNamespaceDependency,PendingUploadRelocation,CreateAcceptance,SettledDeleteOwner
CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=1 CLOUDDRIVE_TEST_DIRECTORY_MOVE=1 ./scripts/test.sh --suite DirectoryRelocationAdmission,StableIdentifierFailClosed,QueueIdentityHandoff,QueueTimelineProperty,SettledDeleteOwner
CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=1 CLOUDDRIVE_TEST_DIRECTORY_MOVE=1 CLOUDDRIVE_TEST_DIRECTORY_MOVE_DELTA=1 ./scripts/test.sh --suite VFSMutationRevision
```

测试编译工具链必须记录，SwiftUI 宏导致的环境降级不算 App 编译通过。已把 `DirectoryRelocationAdmission` 作为独立测试入口接入 `scripts/test-reliability-gates.sh`；保留原综合套件。未修复失败先列在 P0，不推进普通库开关。文档更新后等待用户确认是否按 P0 开始修复；当前不额外修改业务逻辑。


## 2026-12-23 21:05 优先范围调整：先可靠移动，再开放复杂并发

- 普通文件：每次移动按同一稳定身份提交，远端明确确认之前 Finder 不允许编辑、删除、重命名或再次移动；确认后可继续下一次移动。
- 目录：移动根目录可在准确、无错误的持久 MOVE 前序证明下连续纯移动，子树中的写入、创建、删除、改名及移动一律锁定；未知回执或失败则根目录也锁定。无关目录不受影响。
- 锁定以持久 MOVE 队列为准，不仅检查 UI 同步状态。受理入口在命名空间租约或日志提交时再次校验；已受理任务的后台执行器不受交互锁限制。
- 三位置回环 A→B→C→A 必须验证当前源位置对应的确切移动投影及其传递前序关系；同名和路径相等不是证据。
- 验收：实际队列文件连续四次确认及内容解密、目录八次待确认移动三个父目录、锁定/解锁、陈旧 synced 状态拒绝、原生删除/新建入口拒绝、身份与原远端路径消失。先隔离回归，随后完整回归和可信签名后的真实 Finder 测试；不能将隔离测试当成真实安装验收。


## 2026-12-23 21:12 用户确认：严格移动锁（取代 21:05 的根目录连续排队方案）

1. 单个或多个文件各自持久 MOVE 锁；同一项确认前禁止继续移动、改名、删除和写入。
2. 目录根及所有层级后代只读，禁止新增、移入、移出和修改；后台受理前的上传依赖仍能结算。源/目标槽位按真实加密路径和规范化名称保留，其他目录不受影响。
3. 混选的独立文件、文件夹各有事务；移动中父目录的子项不能再次受理。Finder 通常逐项提交，不将整组伪造为原子事务；在一项确认后立即解锁该项。
4. 同库移动只迁移目录入口，保持目录 UUID 和后代密文；长名保留原格式事务保护。队列、WAL、远端凭证未结算不得提前解锁，未知结果走只读核验与恢复。
5. Finder 能力和继承交互限制、真实受理入口及命名空间租约内均重新验证；旧 relocationOnly 提示也按硬锁处理。普通文件的已下载内容/合法读取保留，尚未具备可靠远端读取证据时冷读可等待确认，不允许猜测旧路径或写入。
6. 验收覆盖真实队列八次确认目录移动（3 层后代、旧新槽、同名大小写、重复根/子项拒绝）、普通文件四次确认移动、混选独立项目及逐项解锁；保留原有已受理队列链的后台恢复机制。真正安装后的访达/五协议端到端验收另列，不以编译代替。

21:18 首轮严格移动测试 6/6 通过（DirectoryRelocationAdmission、FileProviderPresentation、MinimalNativePreview、QueueIdentityHandoff、WALNamespaceDependency、PendingUploadRelocation）。未签名或安装。


### 21:38 build 35 MBP 真实访达移动验收（WebDAV）

- 正式 Xcode 双架构构建，App 与双扩展使用通过 Team/信任校验的证书指纹签名，包完整性通过。实际安装 35，主 App 已运行、Finder 扩展注册；build 1 App 与加密凭证/注册数据库已备份。验收包仅启用列举的合成库 UUID，未开放真实库的预览开关。
- 自动回归 7/7：DirectoryRelocationAdmission、FileProviderPresentation、MinimalNativePreview、QueueIdentityHandoff、WALNamespaceDependency、PendingUploadRelocation、VFSMutationRevision（包括实际旧队列、重启和长文件名的恢复）。此前全量 core-default 183 组有 4 组异常；本轮仅重新确认其中 VFSMutationRevision 已过，其他全量门禁并未宣告通过。
- 在新建 localhost WebDAV 加密库 CD-Live-WebDAV-MBP 上，通过真实 Finder 的 Command-C、Option-Command-V 执行：同一文件 A→B→C→A；三层目录 A→B→A；2 文件+2 目录混合多选 A→C。回到 A 时实际远端 23 项文件完整回到基线（零增删改）。
- 真实服务器暂停一次写请求（实际观察为 MKCOL 外部事务目录）时，Finder 图标确实显示「已锁定」。fileproviderctl 证实单文件、目录根、Nested、Level3、最深 A.txt、混选的两个文件和两个目录及其后代权限均为 `r----et-----`、存在 `transferProtected.inherited`；无关目录和文件维持 `rwdpfetT----`（可写）。
- 单文件确认后恢复 `rwdpfetT----`，稳定 ID 一致、旧路径消失、明文 SHA256 相同。目录确认后完整子树自动解锁；远端仅移除 1 个旧 dir.c9r、增加 1 个同样内容的目标 dir.c9r，其他 22 项保持原值。
- 混选在 21:37:50 四项均为 waiting/只读；File-A 21:37:51、Folder-A 21:37:52、File-B 与 Folder-B 21:37:53 分别恢复可写且明确已上传。最终 4 个旧入口消失、4 个新入口的密文哈希/长度集合与旧入口相等，19 项完全不变，无修改、无重复 dir.c9r 指针。四份文件明文 SHA256 逐项等于原合成样本，全部稳定身份等于移动前。
- 原始证据（项目本机 .build/mbp-live-move.n84Rxc）：before.json、file-A-second-held.txt、file-A-after-release.txt、held-folder-*.txt、folder-A-after.json、mixed-held-*.txt、mixed-final-*.txt、mixed-unlock-timeline.log、after-mixed.json。构建与签名证据：.build/mbp-live-strict-build35-explicit.log、.build/mbp-live-strict-package35-explicit.log、.build/mbp-strict-move-round3.log。
- 已通过的实机范围仅 MBP WebDAV：标准协议其余挂载、真实断网/进程重启的实机窗口尚需复验，不能因此全量正式发布。不要误把 fileproviderctl 的 isUploaded（移动过程中可能仍显示旧内容已上传）当作 MOVE 事务确认；应同时检查继承锁消失、远端物理入口及实际队列。


### 21:59 与 内部集成分支上游删除修复合并

已快进 main 至 `989cd23`（另含 `bb726a8`）。删除专用源码、删除入口和上游新增删除回归文件与该提交逐字一致；仅共用交互受理保留 MOVE 保护，不能影响已接受删除的执行、回执或恢复。合并后 14 组专项 12 组通过（包含全部移动专项）；`EncryptedVFSDeleteTombstone`、`SettledDeleteOwner` 同一历史夹具报 412。另从 `git archive 989cd23` 生成纯上游隔离快照，运行相同两组，完全复现同样错误，故未修改删除源码或测试以掩饰。合并证据：.build/mbp-upstream-delete-authority-regression.log；纯上游对照：.build/pristine-989cd23-delete-baseline.log。目前安装的 build 35 是合并前的实机验收版；合并后的代码尚未安装，其他协议实机未验收。

## 2026-12-24 10:46 正式目录移动的混合传输安全复验

- 本轮以 `5e51e91` 为基准；正式库仍走受保护的目录指针移动，持久目录 MOVE 受理仅在编译时授权的隔离测试 UUID/测试 runner 中启用，不扩大实验范围。普通路径持有相交命名空间租约，已有在途写操作阻塞移动，不丢弃其数据；子项继续通过不变的父目录 UUID 寻址。源、目标槽位与根/后代保护仍保留，确认后才清旧入口。
- `VFSMutationRevision` 新增关闭实验开关的三层目录真实 VFS/本地隔离加密库用例：已同步密文、持久未发送上传与仅本地排除项以及模拟已受理下载代次共同存在；走实际 `moveItemValidatingDirectory`。验证根/全部成员稳定身份、目标指针 UUID、旧包装消失、原内容目录及既有密文不变；未发送队列原 ID、目标密文路径、暂存字节不变，移动后实际上传并解密匹配；排除项保留本地字节、无上传队列、无云端副本；读取代次仍被 `FinderReadGeneration.ownsDownloading` 认可。新增已存在包装但子指针查询返回 notFound 的反例：拒绝，原指针字节不变、目标未创建。
- 首次新增用例在原源码失败 `notFound`：依赖父目录枚举实现的精确查询遇到未创建的目标包装时不能提供常规 nil。`CryptomatorFormat.moveDirectoryEntry` 的 `smallObject` 现在只在明确 notFound 后额外准确查询包装本身；确认包装确实不存在方可视为缺项，包装存在/查询错误均拒绝，不放宽版本、内容、目的端占有或非空清理判断。
- 同源编译测试 runner SHA256 `080527c3cea7b1c4233285c2ae07babab7e8d33b95ff779b306bd94e68596a37`：默认专项 3/3（VFSMutationRevision、FinderReadAdmission、FileProviderPresentation），实验专项 2/2（VFSMutationRevision、DirectoryRelocationAdmission），完整默认 183/183、完整 timeline 186/186，全部通过。签名沙盒测试使用同一输入 runner，对六个隔离真实协议 WebDAV/S3/FTP/FTPS/SMB/NFS 目录 MOVE 全通过（短→长→短、目标冲突、循环拒绝、目录稳定 ID、子项密文不变、独立下载一致）；额外 WebDAV 实际服务能力 31/31。目录移动专项不是重新跑六协议全部能力测试。
- 原始日志：`.build/mixed-production-move-20261224/` 中 `default.log`（初次失败）、`default-retry.log`（正例修复后）、`default-targeted.log`、`timeline-targeted.log`、`default-all.log`、`timeline-all.log`、`gates-console.log`、`protocol-move-console.log`、`protocol-move-detail.log`。错误选择器 `default-final.log` 不计测试。当前尚未签名安装新应用；上述不是已安装新版的真实 Finder GUI 验收。下载代次是模拟状态加真实密文校验，非持续网络下载窗口；跨忽略规则移动、全本地未创建根目录、逐个协议的真实 Finder 混合传输窗口及外部并发写仍需另行验证。正式库不直接启用测试功能，不修改 Cryptomator 标准。
