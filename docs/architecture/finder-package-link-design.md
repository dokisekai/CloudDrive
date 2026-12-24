# 后续 Finder 原生包文件 / 符号链接专项设计

本页是待实现计划，不是验收结果。顺序：先完成常规队列与删除发布，再包文件，再符号链接。所有验证只做明确的 CD-Live-WebDAV 合成库，其他驱动不在本轮开启。采用单写设备规则，不依赖服务端跨对象原子事务。

## 依据与现状

- Apple [Replicated File Provider](https://developer.apple.com/documentation/fileprovider/replicated-file-provider-extension)、[fetchContents](https://developer.apple.com/documentation/fileprovider/nsfileproviderreplicatedextension/fetchcontents%28for%3Aversion%3Arequest%3Acompletionhandler%3A%29)、[WWDC21 原生同步说明](https://developer.apple.com/videos/play/wwdc2021/10182/) 与本机 SDK `NSFileProviderItem.h` / `NSFileProviderReplicatedExtension.h`：包类型、普通文件夹、符号链接、替身须区分；系统创建/修改回调提供一致快照，文件内容需从同卷临时路径交付；符号链接目标在 `symlinkTargetPath`。系统可选 ZIP 形式交付，不意味着云端格式必须存 ZIP。
- Cryptomator [Vault Cryptography](https://docs.cryptomator.org/security/vault/)（Format 8）及 [Vault Format History](https://docs.cryptomator.org/misc/vault-format-history/)：目录通过 `dir.c9r` 指向真正的内容目录，长名 `.c9s` 包装、符号链接使用加密的 `symlink.c9r` 目标。现有 `VFSNodeKind` 已有符号链接类型，但真实 `VirtualFileItem`、DB、同步和 Finder 路由未贯通。
- 既有 `FileProviderItem` 根据目录后缀识别原生包类型，但 `FinderCreateRoute` 目前拒绝目录 URL 内容，属于安全拒绝，不算支持整包。此前 Finder 原生 RTFD 复制真实交付整个目录 URL，已保留失败的原本地文件，不能以普通目录递归测试冒充成功。

## P2-A：原生包文件（先做）

| 阶段 | 设计与完成条件 |
|---|---|
| A1 快照与安全校验 | 识别 `.package` 的真实目录 URL；冻结递归文件/目录清单（路径、类型、大小、SHA-256、修改时刻），拒绝路径逃逸、碰撞、未实现链接，失败保留源；同卷安全临时工作文件、写入及父目录 fsync。 |
| A2 持久受理 | 包级操作记录采用系统 replay ID 及确切 vault/父身份/根身份，保存清单、子项验收进度与待传输载荷。使用现有加密库的逐项创建、内容受理、上传和身份机制；不要按名字猜测上次操作，更不能用普通文件 ZIP 代替目录结构。写完持久清单后才允许向 Finder 确认接受；中断时可恢复，幂等无重传。 |
| A3 下载 | 读取标准加密目录的确切子树、生成原生同卷临时目录 URL；逐项内容证明，取消/失败不交付残包。文件由 Finder 管理，应用只保留在途内容。 |
| A4 修改 | 以包级内容版本校验编辑快照，比较子项清单，稳定已有身份。按真实差异受理新增、修改、删除（不整个重传）；包根 revision 和工作集通知需反映任何子项改变；访达将整包视为一个文件，内部不作为独立工作集重复发布。 |
| A5 其他操作 | 包的复制创建独立目录 ID 和子项身份；移动/改名遵从目录指针规则；删除递归清理包的标准加密子树。固定/取消、移除下载、目录进度聚合重新核对，已同步与未完成状态不可混淆。 |
| A6 验收 | 实际 TextEdit 新建 RTFD 含文字、附件、嵌套目录；云端/本地/部分物化→下载，修改文字和附件、重命名/移动、同名副本、删除、断网和重启，比较解密哈希、目录 ID、密文对象、队列与 Finder 包类型。默认与专项回归均需通过。 |

## P2-B：符号链接（在原生包完成后）

1. 在格式/VFS 表达中区分 `isDirectory` 与明确链接节点；普通 `.c9r` 及 `.c9s` 包装都识别标准加密 `symlink.c9r`。加密及认证链接目标文本；不跟随链接读取目标、不把目标文件上传、不容许相对路径越界越过应用自身的工作区。是否允许创建绝对目标应由明确的用户行为和操作系统链接规则决定，应用本身绝不自动访问。
2. `NSFileProviderItem.contentType == .symbolicLink` 与 `symlinkTargetPath`，创建/修改从系统目标属性受理，不把链接内容当零字节普通文件，不直接使用 `FileManager` 追踪目标。
3. 读取/列表与元数据版本、改名/移动/删除，任何操作只针对链接自身的密文结构；验证断链、相对链接、绝对目标的安全边界、长名、重复副本、上下级混选、失败/断网恢复。
4. 与标准 Cryptomator 客户端双向互操作；真实 Finder 链接可呈现，系统本地行为和应用同步权限边界清晰。独立可选回归、完整编译部署与全量验收后才标记完成。
