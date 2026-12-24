# CloudDrive 历史缺陷分层分析

> 分析日期：2026-12-12 · 数据源：git 历史（HEAD `9fedff9`，2026-10-03 ~ 2026-12-12）· 本文件仅供人类阅读，不作为测试输入。

## 1. 目的与口径

回答一个定位问题：**这个项目历史上出过的问题，主要落在哪一层？**

按故障发生的位置，把历史缺陷分成四类：

| 编号 | 层 | 含义 |
| --- | --- | --- |
| 1 | 虚拟盘 ↔ 软件通信 | File Provider / appex / 域注册 / Finder 状态 / 通知 / 挂载生命周期 |
| 2 | 通信后加解密 / 路径解析 | Cryptomator 格式、文件名/目录名加解密、密文路径构造与解析 |
| 3 | 统一文件访问抽象层 | VFS Provider、同步引擎、队列/WAL、持久层、事务与恢复 |
| 4 | 某个网盘驱动 | WebDAV / BaiduPan / S3 / SMB / FTP / 123Pan / Local 各后端实现 |

统计口径：

- 只看 `fix:` 类提交（功能缺陷修复），**剔除 1230 条 `docs(team)` 流水线噪声**。
- 一条提交可能跨多层；"数量级"是**按主要根因**人工归类的估算，不是精确计数。
- 关键词命中数存在重叠，仅作交叉验证。

## 2. 数据基线

- 总提交：1543
- `fix:` 提交：101
- 提交信息中出现的不同 `DEF-NNN` 编号：88
- 关键词命中（可重叠）：网盘驱动 23 / 加密路径 14 / FP 通信 15 / 抽象同步事务 54

> 关键词法会把"同步层修复里顺带提到 BaiduPan"的提交重复计数，所以"抽象同步事务 54"偏高、实际去重后约 30+，但**排序不变**。

## 3. 结论

**四类历史上都出过，不是单一原因。主因是第 3 类（统一文件访问抽象层 / 同步事务）。**

- **第 3 类是历史"主病"**：数量最多、最系统，几乎所有跨切面一致性缺陷都堆在这里。这与 `docs/architecture/data-safety-review.md` 开篇结论一致——"文件内容、操作队列、同步元数据、VFS 数据库和 Finder 状态没有统一的提交与恢复机制"。修复方向也正是把散落逻辑收敛为事务化提交 + 权威单一存储。
- **第 4 类不是"某个网盘驱动坏了"，而是 BaiduPan 这一个后端长期高产 bug**（token 轮换 / 上传 / 续传 / 脱敏 / 假 404），现处于维护态——token 获取/轮换机制已完成一轮系统性修复（防震荡 / 防陈旧覆盖 / delete 闸门 / 加密一致性），稳定性待真实环境周期验证后解除维护态。WebDAV 自身问题主要是 RFC 协议语义（条件写、207 逐项、DELETE 条件头），且修复落在抽象层而非驱动特例。S3 / SMB / FTP / 123Pan / Local 已在工厂中硬禁用。
- **第 2 类是"少而狠"**：数量少，但任何一条漏掉都会造成远端密文路径断裂、子树不可达。
- **第 1 类数量最少，但用户感知最直接**；且它经常是第 2/3 类根因表现出的"假象"。

## 4. 分类证据

### 4.1 第 1 类：虚拟盘 ↔ 软件通信（~10）

| DEF / 提交 | 故障 |
| --- | --- |
| DEF-057 | FolderProgressAggregator 前缀兄弟边界误判（`/m/CD-Vault` 与 `/m/CD-VaultB` 互清） |
| DEF-084 | 域 userInfo 明文秘密通道（域配置泄漏凭据） |
| DEF-246 | 通知通道明文秘密（appex 唤醒信号夹带凭据） |
| DEF-226 | 解锁失败路径 `currentVaultId` 残留 |
| DEF-238/239 | masterkey 删除吞错 / App 删除连接错误链 |
| DEF-100 | 新建同名文件 `filenameCollision` 预检位置 |
| DEF-094/101 | ModifyItem `.nosync` 恢复段 / `performResumeSync` 原子性 |
| 4d46620 | 上传成功后 `-2009` 钉死（版本基座 `local:`→`etag:` 未通知系统） |
| a09a5b1 | 目录删除 / Finder 状态 / 安全驱逐闭环 |
| 34843c3 | pin/unpin Finder 动作注册键 |

### 4.2 第 2 类：通信后加解密 / 路径解析（~9）

| DEF | 故障 |
| --- | --- |
| DEF-152 | Cryptomator 长名 deflate 补位，对齐官方 28 字符目录名 |
| DEF-066 | 加密 vault + `directoryId=nil` 删除绕过 format 层，直删密文路径 |
| DEF-220 | 写侧 `.c9s` 双孤儿清理（条件 DELETE + 412 留痕） |
| DEF-027 | `name.c9s` 上传吞错，产生不可逆半成品 |
| DEF-042 | VFS 双 Provider `.nosync` 改名产生远端孤儿 + `localPath` 悬空 |
| DEF-044 | `updateContext` 的 `isEncrypted` 三态守卫（宁可不更新，不可误清） |
| DEF-183 | `shouldIgnore` matcher 双形态（密文 `row.name` / 明文 `metadataStore.name`） |
| DEF-096 | bootstrap 保留 access 分支明文 bind → 双 encryptToken |
| DEF-026 | 加密临时文件安全处置（独占子目录 0700） |

### 4.3 第 3 类：统一文件访问抽象层 / 同步事务（~30+）

| DEF | 故障 |
| --- | --- |
| DEF-002 | 默认 `readRange` 负数/溢出陷阱（clamp 前置 + UInt64 域） |
| DEF-028 | SyncService+Execution 三修（412 直透 / 锁错误子串 / 相对路径递归破环） |
| DEF-029 | drain 代次 token（注册窗口原子化） |
| DEF-032 | `forkBothWithSuffix` 分叉登记崩溃原子性 |
| DEF-034 | OfflineSyncQueue 查询吞错显式降级 |
| DEF-035/036 | 队列重定位 `remotePath` 前缀级联重写 + Schema 迁移容错 |
| DEF-037 | `moveDirectoryMetadata` 全量加载 → SQL 前缀查询 |
| DEF-039/041 | 缓存策略 Bool 化 + 先写库后通知 |
| DEF-050 | FileUploader etag 条件写契约 |
| DEF-051 | FileOperationTracker 死锁删除 + 读线程契约 |
| DEF-061 | 同步 `listDirectory` 消除 sync-over-async |
| DEF-076 | 条件写族（downloadRange clamp / copy 条件头 / TOCTOU） |
| DEF-110 | VFSDatabase 门面 fail-closed |
| DEF-168 | `relocate tmp + rename` 原子发布 |
| DEF-182 | `fetchCleanDirectories` LIMIT 分页 + 游标续拉 |
| DEF-196/204 | 补偿 CAS 回退 / WAL 代次悬空根治 |
| DEF-208 | create 路径 412 分叉副本 |
| DEF-218 | 触发器 clobber `If-Match` 基线红线 |
| DEF-227/228/236 | 墓碑消费链（CAS 断桥 / 谓词白名单 / 目录级联） |
| DEF-233 | `restorePreparedMetadata` Date ULP 零容忍 |
| DEF-012/014/016/017/018/020/023/098 | 持久层与支撑层：死代码、日志、损坏分类、事务原子化、静默吞错 |

### 4.4 第 4 类：某个网盘驱动（~10）

| DEF / 提交 | 故障 |
| --- | --- |
| DEF-006 | BaiduPan 脱敏对称清理（replacingSecret） |
| DEF-070 | `rtype=1→2` 关闭 TOCTOU 静默改名 + errno 重映射 412 |
| DEF-071 | BaiduPan decode print 红线 + fail-closed 家族 |
| DEF-074 | BaiduPanTokenStore 残余四缺陷 |
| DEF-103 | TokenStore single-flight 三联修 |
| DEF-126 | TokenStore catch 分型（401 才 markNeedsReauth） |
| DEF-128 | fileManager 递归 `retryOnTokenExpiry` 闸门 |
| DEF-153 | token / dlink 明文落日志红线 |
| DEF-213 | dlink pretty JSON 空白变体掩码 fail-closed |
| 3c25daa | BaiduPan 间歇性假 404 探测退避重试 |
| DEF-003 | 123Pan（已禁用后端）对称清理 |

## 5. 关键洞察：症状层 ≠ 根因层

**第 1 类症状，根因常在 2/3 类。** 典型：

- 用户看到"删除/编辑/移动被 `-2009` 钉死"（像 File Provider 通信问题），
  根因却是 `CloudDriveContracts/Sync/ContentRevision.swift` 的**内容版本基座**
  `local:`→`etag:` 翻转未通知系统（提交 `4d46620`）。
- 这类"假 1 类"极易误判：修 FileProvider 层没用，得回到版本/抽象层。

**第 2 类缺陷优先表现为"文件看不见 / 空目录 / 路径对不上"**，
因为加密路径构造错一步，远端密文就整体不可达；它不会像第 1 类那样报明确错误码。

## 6. 以后定位问题的对照表

| 症状 | 优先怀疑 |
| --- | --- |
| 访达报 `-2009` / 删除编辑被拒 | 1 类表象，实则 3 类（版本基座 / itemVersion） |
| 图标 / 进度不刷新、文件不出现 | 1 类（域注册、进度聚合、通知信号） |
| 文件看不到、空目录、路径对不上 | 2 类（加解密路径构造）或 3 类（VFS Provider） |
| 上传失败、续传错位、401/404、token 掉线 | 4 类（后端驱动，重点 BaiduPan） |
| 崩溃后数据不一致、墓碑复活、队列重复 | 3 类（事务 / WAL / 恢复） |

## 7. 局限

- 归类基于提交标题与正文的人工判读，同一条提交可能跨层，数量级是相对权重而非精确统计。
- 早期工作区曾有多 agent 并行、缺陷池（`DEF-*`）与流水线产物；本分析只依赖 git 可达的提交，已剔除 `docs/team` 噪声。
- 第 4 类的"高产"部分是流程因素：BaiduPan 曾长期是重点迭代后端，缺陷曝光密度高于其他后端，不必然代表其代码质量更差。
