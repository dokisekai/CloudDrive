# 原生 Finder 复制：快照、持久队列与 Cryptomator 格式验收

2026-12-23，基线 `799a5cc`，隔离验收 build 36。用户确认保留原生 Finder，不加入自定义复制入口，不统一锁定普通新建文件；MOVE 的严格继承只读锁和上游 DELETE 专用逻辑保持原样。

## 1. 为什么 COPY 不照搬 MOVE 锁

- macOS replicated File Provider 的 `createItem(basedOn:fields:contents:options:request:completionHandler:)` 用于新建或导入。模板 ID 标识新对象（重启重放可保持），不是复制源 ID；内容 URL 由系统提供。文件夹无内容 URL。不存在标准的源身份参数或整批复制完成回调。
- `NSFileProviderUserInteractions` 的 Copy 谓词可以检查现有源/目标状态、阻止操作或显示提示，但不是持久事务受理回调。不能用名称、大小、哈希、读取请求和最近剪贴板推测复制源。
- VFS 的 `copyItem` 有显式源 ID，但不是当前原生粘贴入口。自定义「安全复制到…」能建立双方持久锁，用户于 22:04 明确选择不采用。
- 22:07 最终选择：原生复制不增加全局创建/上传锁，目录允许 Finder 继续创建子项。已有移动事务的严格锁仍有效。不能声称整批复制在同一时点原子捕获，或确保源一直只读。

Apple 资料：
- https://developer.apple.com/documentation/fileprovider/nsfileproviderreplicatedextension/createitem(basedon:fields:contents:options:request:completionhandler:)
- https://developer.apple.com/documentation/fileprovider/nsfileprovidercustomaction

## 2. 执行规则

1. Finder 复制（⌘C / ⌘V）逐个创建新文件和新目录。本地文件夹导入走相同标准入口，不使用内容相等推测源身份、不依赖云端 COPY。
2. 文件内容先由 `PendingContentStager` 生成并持久化独立快照；`acceptCreatedFile` 在命名空间租约内分配目标身份及持久受理记录，再启动同步队列。父目录与子项依赖按受理关系结算。
3. 新目录取得独立目录 ID 和加密指针，递归复制不共享原目录的指针；创建官方 `dirid.c9r` 备份，短名称、长名称及 `name.c9s` / `contents.c9r` 按格式处理。不增加加密库私有元数据。
4. 后续目标修改保留自己的内容版本与身份，旧回执不得覆盖更新；原件与副本后续变更彼此独立。真正的远端冲突需保全数据而非覆盖；断网和重启从既有持久任务及证据恢复。
5. Finder 本地粘贴完成不等于远端完成，保留真实上传状态。不能因为单个父目录的创建成功就把尚未上传完成的已受理子项算成全部完成。
6. 同库原生复制的验收不等同于跨库、每一类故障窗口和每一种协议的实机验收。所有测试限明确隔离域，不修改正式库及删除专用逻辑。

## 3. 本次真实验收

环境：MBP，WebDAV 独立保险库，build 36 由官方打包和安装脚本双架构签名安装。正式库未参与。用系统真实 Finder 按键完成：

| 用例 | 结果 |
|---|---|
| 单文件 | 通过 |
| 单文件夹（含空目录） | 通过 |
| 多文件（含零字节） | 通过 |
| 多文件夹 | 通过 |
| 文件＋文件夹混选 | 通过 |
| 多文件、多文件夹、深层混选（含中文路径、长文件名、空目录、大文件） | 通过 |
| Mac 本地完整嵌套目录导入 | 通过 |
| 已上传后，分别修改原件和副本 | 通过 |

证据：
- 六组复制：源 52 个对象；最终 86 个对象的 Finder 同步及各自的稳定身份全部确认，36 份原件／副本文件哈希一致。
- 真实远端 133→184 个物理密文对象，新增符合预期 51 个，旧对象零删除、零修改，16 个新目录指针及备份，无重复目录 ID。
- 系统移除六组副本下载后，18 个目标文件物理数据块全部为零；实际重新读取，18 个副本及源哈希通过。
- 独立读取只读密文快照，验证程序仅链接官方 CryptomatorCryptoLib（不链接 CloudDrive 格式实现）：36 个文件、50 个子目录、51 个含根的独立指针及加密目录 ID 备份，2 个长名称包装均匹配。
- 本地文件夹导入：5 个文件、8 个含根目录，13 个对象全部确认；远端增加 22 个预期对象，原有密文及本地原内容未更改。独立官方 cryptolib 解密 5 个文件、7 个子目录、8 个含根指针及 1 个长名称包装通过。
- 分别修改单文件副本与另一个多文件组的原件：36 份哈希符合预期、稳定身份全保持；云端只修改了对应的两个密文对象，无新增、无删除、无重复目录指针。
- 10 组复制、创建、身份、队列、移动及格式专项全过；验收器 7 个正反例全过。
- 同源全量 182/186。4 个失败 `EncryptedVFSDeleteTombstone`、`FinderMetadataRouting`、`DirectoryDelete`、`ManagedLongMoveJournal` 均在纯上游 `989cd23` 独立复现。没有修改删除专用代码或断言掩盖这些缺陷。因此只报告本次 WebDAV 复制实机通过，不宣称整个项目全量回归绿色或多协议正式验收完成。
- 这次无需修改 COPY 产品代码：现有不可变快照及持久受理正确通过上述案例。新增验收脚本及文档；用户的未提交 Xcode 配置保持不变。

## 4. 复验

- `scripts/test-finder-native-copy-matrix.py`：六组隔离样本准备及源/复制/冷读证据；仅接受两个精确 WebDAV 隔离域 ID。脚本不执行复制，实际操作必须使用 Finder。验证器拒绝错误域、额外或缺失对象、复用身份、篡改原始密文、未确认状态、长名格式错误或缺少实际密文证明。
- `python3 scripts/test-finder-native-copy-matrix-regression.py`：验证器 7 条正反例，无真实挂载写入。
- `scripts/verify-native-copy-ciphertext.swift`：仅限位于 independent 目录下匹配指定合成保险库的密文快照；标准输入传入合成保险库密码，不将密码放进源码/文档。编译示例（完成 `scripts/test.sh` 后使用已编译的官方库）：

```bash
dd="$PWD/.build/out/Products/Debug"
swiftc -I "$dd" \
  -Xcc -fmodule-map-file="$PWD/.build/out/Intermediates.noindex/GeneratedModuleMaps/scrypt.modulemap" \
  scripts/verify-native-copy-ciphertext.swift "$dd/CryptomatorCryptoLib.o" \
  "$dd/Base32.o" "$dd/scrypt.o" -o .build/independent-copy-verify
# 在独立密文快照上运行：
# .build/independent-copy-verify <snapshot> <manifest.json>
# 本地导入清单采用 mount/run/files/directories 格式，加 --local-import
```

本次原始证据保存在本机忽略目录 `.build/native-copy-20261223-2210/`，含完整回归、纯上游对照、源/目标清单、冷读结果、独立解密、本地导入、后续编辑证明和 build 35 回退压缩包。不提交密文、明文、密码、日志或用户配置。

## 5. 22:30 注册表完整性复核

- 逐项解析 `RegressionCatalog.swift` 与 `full-regression.log`：193 个注册套件，其中 186 个默认套件，实际序号 1–186 完整、唯一，计划与执行集合差为空，时间线开关启用；相对于上游 `989cd23` 注册表只添加一项，没有移除注册项。
- 7 个独立专项均已运行：`DirectoryRelocationAdmission`、`VaultDeleteOperation` 通过；`SettledDeleteOwner` 为与默认 `EncryptedVFSDeleteTombstone` 同源的历史 412 失败，纯上游已复现；补跑 `S3RedirectHardening`、`WebDAVErrorAudit`、`HTTPUploadProgress`、`S3Download` 均退出 0。
- 汇总：193/193 已执行，188 通过、5 失败，所有失败均有纯上游同类失败证明。新增验收器 7 条独立正反例通过。协议层四组补测是实际本地 TCP fixture，不代表所有协议的远端实机挂载均已复验。
- 证据：`.build/native-copy-20261223-2210/optional-summary.txt` 及四份专项日志、前述同源全量和上游对照日志。

## 6. 22:38 五套历史回归修复与最终全量

用户要求修复 5 套历史失败。根因均为旧测试夹具和入口断言滞后于上游单写者删除与精确 Finder 回执实现，不改变产品逻辑：
- `EncryptedVFSDeleteTombstone`、`SettledDeleteOwner`：真实种子远端对象，模拟器要求 basic DELETE 前有精确已观测强版本，记录实际 wire 参数和删除后不存在的证明；版本冲突零物理写、失去响应不得盲重放、身份复用、WAL 失败回滚、目录顺序和 104 条墓碑断言保留。
- `DirectoryDelete`：Depth 0 必须返回实际被查询 sidecar，验证删前版本与删后缺失，新增列表后版本改变零 DELETE 负例；父集合只能在副文件确定缺失且为空后解除。
- `ManagedLongMoveJournal`：副文件 cleanup 允许仅在独立准确强版本预检后 basic DELETE；内容源与操作标记仍按原条件写。11 个健康/故障窗口全通过。
- `FinderMetadataRouting`：区分已持久删除回执的精确恢复与必须解析当前稳定身份的新操作；验证先授权再恢复、只允许精确 ID + 有效版本 + 已确认回执，普通本地回调仍需解析真实身份。

最终同源复验 `final-193-default.log` 186/186 和 `final-193-optional-summary.txt` 全部 7 个专项退出 0，共 **193/193，零失败**；未删除或停用任何测试。五套问题均专项复验后再次进入最终全量，未修改 `Sources/` 或用户 Xcode 项目配置。build 36 的生产业务逻辑不变，测试与文档完善尚待提交。

## 六协议操作矩阵与直接删除契约补齐（2026-12-23 MBP）

- 隔离库：WebDAV、S3、FTP、FTPS、SMB、NFS；每库六种对象组合（单文件、单目录、多文件、多目录、混选、多层嵌套混选）。依次验证新增、修改、复制、重命名、原生移动、删除独立副本，核验内容 SHA-256、稳定身份、密文对象变化和原件保留。入口：`scripts/test-finder-operation-matrix.py`。每次仅接受明确的合成保险库域 ID、独立运行目录及成功的前置阶段报告。
- 已安装 build 36 的 WebDAV 实机矩阵全部通过；其余五个新建独立测试库已挂载，等待新验收版。证据目录：`.build/finder-all-protocols-20261223-2242/WebDAV/`。不将其他协议的驱动测试冒充 Finder 实测。
- 六协议首轮深测发现 31 个失败：公共直接删除帮助函数统一调用无条件 DELETE，而 S3 和 NAS 文件驱动需要经验证的强版本；VFS 内部删除的公开快照与原始目录回调也存在元数据投影差异。修复明确声明 `requiresVersionedFileDelete`，WebDAV 保留原始基本 DELETE 与前后核验，其他驱动传递此前接受的确切版本，缺证据或版本变化拒绝，已不存在不重发；VFS 比较同一持久元数据投影。
- 第二轮 327 通过、2 失败，均为 FTP/FTPS 真实目录 RMD 成功而后续 CWD 返回歧义 550；物理父目录列表确认缺失后才将 550 转为 notFound，现存但拒绝访问仍保留错误。保留原始失败日志，补实际服务器拒绝列举的正反用例。
- 修复后的全部 186 套默认核心回归已通过；另外七套及最终六协议传输、压力测试、新版签名和真实 Finder 全矩阵仍需按最新结果验收。
- 不使用额外的云端自定义文件、回收站或协议专属业务删除流程；Cryptomator 原生格式和既有安全事务区约束不变。仅精确合成库 UUID 开启本次验收机制，其他保险库不启用。
