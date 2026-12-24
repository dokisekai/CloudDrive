# CloudDrive 测试资产总入口与验收清单

当前版本：[v0.2.0 build 50 验收记录](v0.2.0-build50-validation.md)。历史测试记录保留在 archive/acceptance。

更新：2026-12-24。以单设备在原生 Finder 中正常操作加密库为主，外部变化以最终正确为目标，不要求秒级多客户端实时。这里是测试资产索引和验收方法，不是承诺所有不可枚举的网络/OS 时序都已测过。精确结果以当次源码版本、构建号和实际证据为准。

## 1. 测试层次与一键命令

| 层 | 入口 | 职责 / 证据 |
|---|---|---|
| 源码注册表 | `./scripts/test.sh --list` | Swift 测试目录、有效套件名及可选入口的权威清单；只有列出不代表运行。 |
| 开发定向 | `./scripts/test.sh --suite VFSListingFailClosed,EncryptedVFSDeleteTombstone` | 只执行变更相关的测试；可 `--group Cache,FileProvider`，参数必须使用注册名而不是文件名。 |
| 一键核心 | `./scripts/test-reliability-gates.sh core` | 默认与开启时间线两个明确配置全量回归，另跑重点历史、可选专题和合成证据校验。 |
| 一键协议 | `./scripts/test-reliability-gates.sh protocol` | 六种标准协议隔离真实服务器，传输/范围/并发、WebDAV MOVE 连接故障、目录入口移动证明。 |
| 本地化门禁 | `./scripts/test-reliability-gates.sh localization` | 80语言（82目录）资源、格式、原生菜单、SwiftUI适应性布局；可设 `CD_TEST_RELEASE_APP` 检查真实构建包。 |
| 正式自动门禁 | `./scripts/test-reliability-gates.sh all` | 串行核心、本地化布局与协议门禁；任一步失败保留日志并返回非零。可 `all --dry-run` 核对计划，绝不视为通过。 |
| 实机计划 | `./scripts/test-reliability-gates.sh live` | 仅打印计划，实际写入/GUI 需已知 App 版本、用户授权、准确隔离域和物理证据。 |
| 编译、签名、安装 | `./scripts/install.sh --universal` | 完整 Xcode、两架构、签名注册。先验证传输空闲和可回退，安装本身不等于通过。 |

完整门禁使用独立 `CLOUDDRIVE_TEST_SHARED_DIRECTORY`，保留 `.build/reliability-gates.*` 的源码版本、工作区状态、日志与结果。旧 `--regression-only` 是 `--all` 去掉 Smoke 的子集，不重复全量默认分支；`--webdav-only` 是历史选择器，不用于精确 WebDAV 专项，使用 `--group WebDAV`。测试可由脚本独立执行，不依赖 AI；真实原生 Finder 手势仍需要已登录的 macOS GUI 会话。不要运行测试账户授权、生产库写入或删除生产数据，BaiduPan 直连保持停用。

## 2. 本项目核心业务验收矩阵

| 范围 | 要求与覆盖 | 对应可追踪证据 |
|---|---|---|
| 日常文件操作 | 新增、修改、删除、移动、复制、重命名 × 单文件、单文件夹、多文件、多文件夹、文件夹/文件混选、深层嵌套混选；空文件、空目录、中文 Unicode、长名。 | [build 37 六协议 216/216 真实 Finder/挂载矩阵](../archive/acceptance/build37-six-protocol-finder-coverage.md)；build 41 S3 挂载六种形状 × 六种操作再次全过；模板不重新声称 216 个 UI 手势均在 build 41 重跑。 |
| 身份、版本和目录移动 | 本地父链与目标祖先、同库目录只迁移 Cryptomator 入口；移动保护只读，完成后释放；同名 A→删除→B→删除→C 新身份；旧回执不作用新代次。 | [场景矩阵](../archive/acceptance/reliability-scenario-matrix.md)、[目录快照](settled-directory-snapshot-regression.md)、[目录格式证明](../architecture/formats/settled-directory-format-proof.md)、[文件变更回归](legacy-file-mutation-acceptance-regression.md)。 |
| 复制独立性、传输和队列 | 原生 Finder 普通复制，不假设可锁源；独立副本哈希和密文，原件不改变；上传/下载方向独立，等待/半程/确认/失败/取消、父进度聚合、动态并发名额、旧回执不误标。 | [传输与副本验证](finder-transfer-copy-lifecycle-regression.md)、[队列状态](finder-queue-state-regression.md)。后来合并的固定下载/等待取消源码已做合并专项；安装版与合并源码区别见下。 |
| 下载、固定及驱逐 | 本地断网可读已下载内容，冷下载/随机范围按能力；固定、取消固定、父链继承及可验证的系统数据块状态；不得清理待上传内容。 | [固定下载专项](finder-retention-regression.md)、[system-first](../archive/decisions/system-first-local-storage.md)、[防误删除验收](../archive/acceptance/build38-finder-retention-regression.md)。 |
| 删除与故障恢复 | 冷目录/部分索引准入前物理成员与强版本补全、六协议真实正反24项及NFS六根多层、未知对象/版本冲突负例、远端删除证据、exact identity、墓碑、非空目录/长名侧文件、错误/断网/响应丢失/重启、未发送取消、真实冲突不覆盖、同名重建独立。 | [加密库删除回归](encrypted-vault-delete-regression.md)、[长名变更证明](../architecture/formats/shortened-file-mutation-proof.md)、[故障窗口计划](live-fp-fault-window-test-plan.md)、EncryptedVFSDeleteTombstone 等核心。 |
| 目录缓存、增量列表 | 可信空/未知不混淆；冷/热/过期/慢网、分页、断网保留、同库隔离、旧身份退役、外部恢复为新的稳定身份与新增事件、单设备本地变化即时可见。 | [目录缓存设计与 build 39–41 实机验收](../architecture/directory-presentation-cache-design.md)：31/31 目录专项、10 项恢复正反例、实际外部删除及恢复。 |
| 一致性扫描 | 每库全量或最近改变目录，从上次成功检查点到本次高水位；失败不推进；哈希不可取得时明示未证明。 | [一致性扫描方案](../architecture/remote-consistency-scan.md)、[历史路线与验收](../archive/plans/reliability-validation-roadmap.md)、VaultConsistencyScan。 |
| 加密与协议安全 | Cryptomator 格式、独立解密、错误密码、身份版本、条件读写、长名原生格式、权限失败、协议能力声明及历史禁用协议保护。 | [统一驱动合同](../architecture/storage-driver-contract.md)、[实现门禁清单](reliability-regression-coverage.md)、六协议真实隔离测试。 |

### 最近已验证证据（不要跨版本混淆）

- **Build 41 目录缓存候选**：同源默认 183/183、时间线 186/186，六协议 331/331 + WebDAV 31/31 = 362/362；外部同名恢复与缓存 4 个定向套件通过。已真实安装、签名核验；原生 Finder 曾在 WebDAV 服务器停顿时保留目录，build 41 原始测试文件重新出现并实际下载明文 SHA-256 相同、远端密文字节未变，单设备新增和 S3 实际挂载操作矩阵通过。
- **已同步的合并源码**：`8f1b5d2`（包含 build 41 缓存修复，同时合并后续固定下载和等待传输取消改动），合并定向 9/9 通过，2026-12-24 02:32 internal integration branch 与本地已核验一致。它不是已安装 build 41 的完全同一构建；不要将合并后专项误写为同一发布包全量/实机验收。
- **最新 P1 候选（WebDAV 优先）**：在基线 `a0f5172b` 合并后，默认 183/183、扩展 186/186 均通过，最终签名安装直连版本；真实目录首建、单文件首建、已有文件修改半程断网删除、重启恢复、同名新身份与物理密文基线核验通过。特殊包与符号链接仍按[独立设计](../architecture/finder-package-link-design.md)实施，不等同已通过。
- **历史 GUI 场景证据**：build 37 的 216/216 为六协议 × 六种对象 × 六操作覆盖，不是源代码行覆盖率；此前大文件、压力和各种协议回归按各报告的版本/范围独立成立。真实挂载脚本不冒充原生 Finder 点击/剪贴板手势。
- **本次测试沉淀**：仅整理目录、门禁和证据；额外实际运行 4 个纯合成证据/准入脚本通过，门禁 shell 语法、dry-run、live 清单通过。没有因文档和门禁编排变化重新运行整套全量、打包或安装。

## 3. 脚本职责与安全边界

| 分类 | 项目脚本 | 不应混淆的行为 |
|---|---|---|
| 核心 | `test.sh`, `test-reliability-gates.sh`, `test-namespace-admission-policy.sh` | 隔离回归与准入验证；试验开关仅指定隔离进程/库。 |
| 真实协议服务器 | `test-storage-protocols.sh`, `test-nas-protocols.sh`（前者为统一入口，后者保留兼容）, `test-standard-deep-standalone.sh`, `test-transfer-contract.sh`, `test-smb-sandbox.sh` | 独立合成服务、真实网络及 signed native bridge；不依赖用户正式账户。 |
| 单协议故障注入 | `test-webdav-loopback.sh`, `test-webdav-move-loopback.sh`, `test-http-upload-progress-loopback.sh`, `test-s3-download-loopback.sh`, `test-ftp-range-loopback.sh`, `test-nfs-pool-recovery.sh`, `test-nfs-unknown-write-recovery.sh`, `test-nfs-mount-lifecycle.py` | 需具备对应本地依赖/隔离服务器；仅可称其明确验证的故障。 |
| 实机隔离操作 | `run-finder-operation-matrix.py`, `test-finder-operation-matrix.py`, `test-finder-live-matrix.py`, `test-finder-native-copy-matrix.py`, `test-finder-delete-matrix.py`, `test-finder-copy-cache-cycle.py`, `test-finder-retention-state.py` | 指定确切测试域、唯一运行名及样本；区分写入执行器、只读验证器与原生 Finder 手势；见 [无人值守手册](finder-native-automation-runbook.md)。 |
| 并发与故障窗口 | `test-concurrent-fixture-matrix.py`, `test-live-fp-fault-window.py`, `run-live-s3-fault-window.py` | 必须证明精确受理、占位、WAL、远端物理边界，未实际命中则记未覆盖。故障服务只能在隔离库、保证恢复。 |
| 上传中断删除实机证据 | `test-finder-aborted-upload-evidence.py`, `test-finder-interrupted-file-evidence.py`, `test-finder-retention-state.py` | 使用独立保存的实际网络半程/断网、原生稳定身份、已取消/已确认队列、退役及物理密文基线证据；只读取证据并校验，不写云端。详见[队列状态](finder-queue-state-regression.md)及[完整计划](../archive/plans/finder-completion-plan.md)。 |
| 合成证据验证（不需打开 Finder） | `test-fileprovider-diagnostics.py`, `test-finder-live-matrix-regression.py`, `test-finder-native-copy-matrix-regression.py`, `test-finder-native-smoke-regression.py`（14项）, `test-concurrent-matrix-evidence.py`, `test-live-fp-fault-window-evidence.py`, `test-live-fixture-queue-history.py` | 检查报告真实性、防伪通过、精确事件/身份归属；这些已经接入 core gate。 |
| 报告和只读证明 | `report-finder-operation-coverage.py`, `verify-native-copy-ciphertext.swift`, `live-fixture-queue-proof.swift`, `finder-native-cua-workflow.js`, `test-finder-native-smoke.py` | 由证据生成覆盖报告、独立解密或只读队列证明；原生 Finder UI 执行清单与证明工具不解锁系统、不重放未知任务。 |

## 4. 按代码目录的完整注册测试目录

`Tests/CloudDriveCoreTests/Runner/RegressionCatalog.swift` 是注册套件的唯一权威，组名及套件名可直接传给 `test.sh`，下表从该文件抽取（193 个注册套件，17 组）。`*` 表示 7 个可选专项，`+` 表示 3 个在全量中仅启用时间线时纳入；默认全量 183，时间线全量 186。任何新增测试都要注册、明确配置、写正反用例并保留真实通过证据。新增脚本要明确是纯合成、独立服务器、实际挂载或原生窗口，明确是否写入数据。

| Group | Registered | Exact suite names |
|---|---:|---|
| `Activity` | 5 | `RateLimitStatus`, `SyncActivity`, `VaultFileDiagnostic`, `ActivityLogTimezoneTest`, `AuditActivityClassification` |
| `BaiduPan` | 30 | `BaiduPanTokenMigration`, `BaiduPanTokenBootstrap`, `BaiduPanSingleFlight`, `BaiduPanTokenRotation`, `BaiduPanOfflineDetection`, `BaiduPanStabilityRecorder`, `BaiduPanLogRedaction`, `BaiduPan`, `BaiduPanConflictSafety`, `BaiduPanFailClosed`, `BaiduPanFlakyProbe`, `BaiduPanListPagination`, `BaiduPanCreatePipeline`, `BaiduPanCopy`, `BaiduPanDelete`, `BaiduPanDownloadRange`, `D072BaiduPanDefectFix`, `BaiduPanQuota`, `BaiduPanPerformance`, `BaiduVaultFormatRW`, `BaiduPanMoveRename`, `BaiduPanRateLimit`, `BaiduPanErrorTaxonomy`, `BaiduPanPrecreate`, `BaiduPanSliceLoop`, `BaiduPanCreateConfirm`, `BaiduPanIntegrity`, `BaiduPanResumeRetry`, `BaiduPanSyntheticETag`, `BaiduPanSameSecondConflict` |
| `Cache` | 6 | `VerifiedCacheProof`, `Cache`, `CacheIntegrity`, `CacheEvictionRobustness`, `MarkEvictedDualWrite`, `CachePolicyNotificationFault` |
| `Deletion` | 10 | `DeleteTombstoneWAL`, `DeletionProofActivity`, `DeletionProofRecovery`, `EncryptedVFSDeleteTombstone`, `DirectoryDelete`, `TombstoneCleanup`, `ExpiredPhysicalReclaim`, `TombstoneMirrorSweep`, `VaultDeleteOperation*`, `SettledDeleteOwner*` |
| `FileProvider` | 14 | `ContentRevision`, `FinderReadAdmission`, `FinderMetadataRouting`, `MinimalNativePreview`, `FileProviderPresentation`, `StableIdentifierFailClosed`, `ItemAliasStore`, `FileOpenSyncStatus`, `DomainRegistration`, `MountUnlock`, `DiscoveryFailClosed`, `EnumerationSyncItems`, `EnumerationAnchor`, `A31CapabilitiesConsistency` |
| `Loopback` | 3 | `S3RedirectHardening*`, `HTTPUploadProgress*`, `S3Download*` |
| `Persistence` | 9 | `SQLiteTransaction`, `SyncDatabaseSchema`, `DriveVaultCountIdentity`, `SyncDatabaseCorruption`, `FileItemRepositoryStepError`, `BrotherRepositoryStepError`, `VaultRegistryDeadBranch`, `RegistrySchemaErrorVisibility`, `ParentIdBackfill` |
| `Queue` | 19 | `SyncCommitPipeline`, `WALScheduling`, `MoveWAL`, `MoveWALVFSIntegrationTests`, `NetworkRecoveryWAL`, `PayloadDedup`, `WALCrashRecovery`, `PayloadJanitor`, `SyncCommitJournal`, `SyncSaveAcceptanceWAL`, `QueueIdentityHandoff`, `QueueTimelineProperty`, `WALNamespaceDependency`, `QueueScheduling`, `QueueVersionPerformance`, `WalLegacyDeduplication`, `JournalDecodeFaultTolerance`, `LeaseFailSemantics`, `WALGenerationNulling` |
| `Rules` | 8 | `PlaintextParentPathNesting`, `IgnoreRulesReload`, `ExcludeSync`, `VaultIgnoreGate`, `IgnoreRuleChangeEvent`, `IgnoreRulesWALReevaluation`, `VaultIgnoreWhitelist`, `VaultEnqueueGate` |
| `Security` | 17 | `SecureEnvelope`, `CryptoSecureTemp`, `CredentialSanitization`, `DriveStoreSanitizationMigration`, `DatabaseSecurity`, `PasswordErrorMapping`, `KeychainRescueGuard`, `CredentialFallbackConsistency`, `SanitizerSymmetry`, `SecretFilePermission`, `ProtocolSecurity`, `MasterKeyDeletePropagation`, `DomainSecretChannel`, `NotificationSecretChannel`, `VaultUnlockFailClosed`, `TokenReauthSemantics`, `ReleaseHardening` |
| `Smoke` | 3 | `VaultSmoke`, `StorageSmoke`, `CacheAndRulesSmoke` |
| `Storage` | 7 | `StorageAvailability`, `SyntheticETagGuard`, `LocalStorageHardening`, `CurrentETagAuthPropagation`, `NetworkMonitorRestart`, `StorageClientDefaultsConditionalWrite`, `ApiBudgetGuard` |
| `Sync` | 19 | `ReadOnlyReviewBlockers`, `Sync`, `SyncSafety`, `CreateAcceptance`, `SyncSaveAcceptance`, `ResumeSyncAtomicity`, `SyncCreateFork`, `SyncStateLifecycle`, `DirectoryReconciliation`, `DataSafety`, `SyncQueueFailureVisibility`, `ForkIdempotency`, `IndeterminateMutation`, `SyncMetadataScale`, `NineStateMachine`, `ReconciliationBackfill`, `MultiDeviceConflict`, `ResumeAtomicityGuard`, `AcceptCreatedAtomicity` |
| `Transfers` | 11 | `UploadRecoveryWorker`, `FetchProgress`, `UploadVerification`, `UploadPipelineETag`, `RemoteDownloadResume`, `CheckpointCorruption`, `PendingUploadFilter`, `UploadIntegrityPipeline`, `ProgressPublisher`, `EncryptedUploadPipeline`, `PendingUploadRelocation` |
| `VFS` | 11 | `ModifyPipeline`, `DEF110FacadeFailClosed`, `VFSMutationRevision`, `DirectoryRelocationAdmission*`, `VFSCopyMovePerformance`, `VFSCopyPipeline`, `SettledDirectorySnapshot+`, `VaultLockUnlock`, `VFSListingFailClosed`, `VFSReadRangeDefault`, `ReconciledNamePlaintext` |
| `Vault` | 15 | `ShortenedDeleteJournal`, `SettledDirectoryFormatProof`, `ManagedDirectoryCreationFormat`, `ManagedDirectoryPointerMoveFormat`, `ManagedDirectoryMoveJournal`, `ManagedLongMoveJournal+`, `ManagedDirectoryCreateJournal+`, `VaultConsistencyScan`, `CryptomatorRandomAccess`, `CryptomatorInterop`, `CryptomatorLongNameDeflatePadding`, `VaultDirectoryStructure`, `VaultFileNameCrypto`, `EncryptedNameMapping`, `CryptomatorLegacyPaddingCleanup` |
| `WebDAV` | 6 | `WebDAV`, `WebDAVConcurrency`, `WebDAVBoundary`, `WebDAVLiveServer`, `WebDAVUploadProof`, `WebDAVErrorAudit*` |

## 5. 发布与复验的最低要求

日常开发的编译/启动/扩展加载和测试范围遵循 [Xcode 实时开发与 Finder 测试标准](../development/xcode-live-development-and-finder-testing.md)。日常修改按受影响范围验证；只有正式发布或用户明确要求全量才做全量。

- 单设备正常操作是主线：检查正确、速度合理、无错误图标/误删、内容与身份正确；不能只验证 UI 数量或队列归零。局部问题先复现、负例防止保护被绕过，再对症修复和复跑。
- 文档/纯测试编排改动：链接、列表、脚本语法、dry-run 和新增合成脚本即可；无需重复编译已验证的产品源码。
- 纯界面：编译、受影响状态与真 UI；单协议：该协议真实能力与共同抽象；核心事务、缓存/身份、数据库、同步或加密：受影响专项和对应真实协议，发现跨模块风险再扩大；正式发行：两配置全量核心、协议门禁、精确签名构建和真实 Finder 验收。见[分级门禁](reliability-regression-coverage.md)。
- 不确定远端结果不能算通过；保留原始数据、精确身份、日志与真实响应，在证据充分时恢复。对 10 万项单层目录流式 SQL 分页、所有供应商及所有并发时序、无限多设备实时同步不做已验收承诺。

## 2026-12-24 10:46 补充：正式路径混合传输目录移动

在既有 `VFSMutationRevision` 中新增正式模式的三级目录/待上传/仅本地/下载代次与现存包装查询失败反例（注册套件数仍 193）。同源默认 183/183、timeline 186/186、定向 3+2 套，六种协议目录移动 6/6 和 WebDAV 实际服务能力 31/31 通过。详细证据和未覆盖边界见[正式目录移动混合传输安全复验](../archive/plans/file-identity-and-namespace-consistency-plan.md)。本次未重新安装应用或执行新版 Finder UI 实机验收。

### build 43 实机复验

[本轮冷目录修复与六协议实机验收](../archive/acceptance/build43-six-protocol-cold-directory-acceptance.md)：216/216 真实挂载矩阵；NFS 独立原生混选复制、移动、删除与冷下载全部通过。新增纯证据回归加入 core gate（第20入口），不改变193个Swift套件注册。历史6条待核验保留，不算本轮新增异常。


## CryptoLib 3.1.0 升级专项（不等于全量发布门禁）

- 固定依赖与源版本：`scripts/verify-cryptolib-version.sh <checkout>`，同时锁定 SwiftPM / Xcode 的 Package.resolved。
- 定向入口：`scripts/test-cryptolib-upgrade.sh`；覆盖主密钥、格式、长名、随机读取、加密上传、历史恢复、安全临时文件和 Finder 打开状态。支持 `--dry-run`，不启动全量。
- 双向互操作：`scripts/test-cryptolib-version-interop.sh <1.1.0 DerivedData> <3.1.0 DerivedData> [旧配置] [新配置]`，独立链接两版官方库，仅创建合成文件。Format 7/SIV_CTRMAC 与 Format 8/SIV_GCM，每方向校验主密钥、目录摘要、3 种文件名和 7 种边界文件长度。
- `Tests/Fixtures/CryptoLibVersionInterop.swift` 为独立互操作夹具，不链接 CloudDrive。普通回归已适配 async throws，增加取消和损坏内容不覆盖旧目标的安全负例。
- 本机 Xcode Run 与真实协议/发布验收独立记录。升级时不把旧版本测试当作新版本验收。正式发布仍依照完整门禁。
- 许可与迁移说明：[CryptoLib 3.1.0 migration](../development/cryptolib-3.1-upgrade.md)；本轮不变更 CloudDrive 自有源码的 MIT 授权或发布 GitHub。


## 非加密直接映射专项

- `./scripts/test-direct-mapping.sh all`：六种隔离真实服务器，各12个应用 VFS/持久队列场景；使用独立读取端证明原始名称与字节，测试根路径、越界、陈旧版本和嵌套加密库保护。可指定单协议。
- 详见 [直接挂载资格与验收](direct-mapping-acceptance.md)。历史原生加密矩阵不等于明文 Finder 实机；首次直连挂载仍须执行最小原生冒烟。


## 明文 / 加密统一混合操作验收（2026-12-24）

- 自动协议回归 `scripts/test-reliability-gates.sh protocol` 同时执行原加密协议契约和明文 VFS 专项；`core` 增加 12 域混合运行器的失败关闭测试。
- 正式实际挂载验收使用 `python3 scripts/run-mounted-mixed-regression.py --manifest <isolated-12-domain-fixtures.json> --evidence-dir <new-local-dir> --allow-write --expected-build <installed-build> --jobs 4`。只有 6 协议 × 2 模式均提供唯一真实 File Provider UUID 和独立物理测试根的清单才可执行；`--dry-run` 不写入任何挂载。每模式 6 形态 × 6 写操作 × 6 协议 = 216 项，合计 432；前置脚手架不计作写操作。每阶段须独立核对本地与远端内容、SHA-256、身份、系统已上传/错误状态；失败保留原现场，后续阶段不执行。不以 CLI 经过真实挂载替代原生 GUI 手势验收。
- 清单条目字段：`mode` (`encrypted` / `plain`)、`protocol` (`WebDAV` / `S3` / `FTP` / `FTPS` / `SMB` / `NFS`)、`mount`、`domain_id`、独立 `physical_root` 或已标记隔离 `container`。加密域使用 `CloudDrive-CD-Live-<protocol>[-MBP]`；明文域 `CloudDrive-CD-Plain-<protocol>-<六位唯一后缀>`。不要填正式用户挂载或凭据。
- Build 44 实测：六明文域均成功挂载。WebDAV/S3 36/36 各通过；WebDAV 原生 Finder 两文件+两多层目录混选复制、移动、移除下载与冷读 SHA 通过。FTP/FTPS/SMB/NFS 新增、修改、复制通过（各 18/36），目录改名未收敛，移动/删除不执行。另发现部分已完成目录迁移的同步镜像换键日志报错，不能据表面文件树判定同步镜像完全健康。修复候选须重跑这些原用例后才能更新此结论。

- Build 45：明文同源六协议独立实挂 **216/216**、六协议应用层 **72/72**、7 套相关回归通过；build 44 旧失败批次远端目录及哈希均自动恢复。旧 NFS 一条 Finder 版本错误和内部镜像换键告警仍在处理，不标为最终交付。当前加密同源实挂尚未复跑。

- 一键正式双模式验收：`bash scripts/test-release-mixed.sh --manifest <12-isolated-domains.json> --evidence-dir <new-dir> --expected-build <installed-build> --allow-write --jobs 4`。先完整 core + protocol（含明文隔离 VFS），再强制 12 域真实挂载 432 项；脚本会校验已安装签名/组件版本与前后 SHA，自动写 JSON 和 `coverage.md`。`--dry-run` 只打印计划，绝不写数据。日常源回归 `test-reliability-gates.sh all` 保持不隐式操作任何已安装挂载；正式发布必须另过上述实挂门禁。原生 GUI 手势、保留下载/移除下载和冷读证据仍逐项独立记录。

- 2026-12-24 build 46：明文/加密双模式实际挂载 **432/432**，同一签名与组件 SHA；最后加密 NFS 原阶段超时但实际确认成功，在同一原始样本上无重放续跑通过，原失败保留。默认 184/184、时间线 187/187。实挂与原生 GUI 手势分别记录。

- 2026-12-24 build 48：同源默认 **189/189**、时间线 **192/192**，五套废纸篓专项、隔离真实 WebDAV 2/2、报告脚本 5/5；build 47 明文断网保留/恢复水合、双模式实际混选移除下载与明文取消保留通过。build 48 自动结算首次初始化冲突的历史测试项，实际 Finder 两项移回原位置、5 项身份及下载状态一致、远端密文未变。见 [Finder 保留下载与恢复验收](finder-retention-regression.md)。

## UI localization (80 planned locales / 82 resource catalogs)

Run `python3 scripts/test-localization.py` for language-key parity, formatting arguments, direct UI literals, and Finder/Quick Action localization resources. The core release gate runs this check automatically. Pass the Xcode-built `CloudDrive.app` as the first argument to also verify the actual packaged language resources.

Coverage: the audit checks the shared 1,333-key translation catalogs, the actual Swift language selection implementation (dynamic language discovery, system preference ordering, positional arguments and English fallback), absence of inline bilingual UI switches, view label lookups, protocol/diagnostic display adapters, and all declared Finder/Quick Action names, badges, warnings and error messages. The built bundle check includes the application and both extensions. The audit additionally checks all authored Swift runtime log templates (including multiline calls), real English operation-stage/status log values while preserving legacy Codable values, and the complete built-in ignore-rule and developer-template display mapping. Database and application diagnostics retain stable English descriptions; localized presentation is separate. Raw server/OS-provided diagnostic strings, actual file names, conflict-copy naming conventions, historic log records, persisted audit identifiers and rule keys remain intact.

Manual acceptance: launch the app in English and Simplified Chinese, select System Default in General settings and relaunch after changing the macOS preferred language. Verify the main window, drive setup, settings, transfer activity, consistency scan, alerts, and Finder contextual actions. Finder and Quick Action follow the host system language; explicit app-only language override does not change Finder. File names, persisted identifiers, protocol tokens and raw diagnostic details must not be translated.

Build 49 native UI spot-check (2026-12-24): English overview and all supported protocol connection forms, provider management, transfer center, Activity Log, Consistency Diagnostics, General/About settings and orphan-domain scanner were opened; System Default was restored to Chinese. Finder displayed the actual Chinese Keep Downloaded action for an existing isolated encrypted fixture without invoking it. English native-extension lookups were validated via Foundation bundle tests without changing the machine-wide Finder language.

For additional language support, see [Localization architecture and adding languages](../development/localization.md).
