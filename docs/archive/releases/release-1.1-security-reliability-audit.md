# CloudDrive 1.1 安全性、可用性及容错性审查

审查时间：2026-12-22 15:45 CST；基线：`9d7cef7`（测试 Mac 已部署 1.1 build 2）。
对象：六类已启用标准协议、协议抽象层、文件事务、凭据持久化、Finder/同步桥接和发布边界。
本轮为**只读代码审查 + 合成故障注入**。没有连接、修改或删除真实网盘文件，没有读出真实凭据；
未替换已安装版本。以下不是安全认证，也不代表任何真实第三方 NAS 已逐一完成 Finder 验收。

## 总结

- 基础功能：上一轮真实服务器与签名沙盒 291/291、WebDAV 31/31、既有可靠性全回归通过；新 App 与扩展已部署。
- 本轮独立五组诊断全部重现缺陷（`scripts/audit-storage-boundaries.py`：退出码 1）。早先通过的功能测试不能覆盖这些负例。
- 当前建议：先修复高风险项目，再开放新增协议用于重要数据；现有 WebDAV HTTPS 挂载可继续日常读取，避免根路径同名目录删除/移动及改动连接端点时复用原密码。
- P0：可能对错误目标执行危险操作；P1：重大安全、数据一致性、可用或恢复缺陷；P2：条件性风险、维护与能力边界，不代表低价值。

## 按优先级排列的发现

| 编号 | 等级 | 发现及影响 | 证据/定位 | 修复及验收 |
|---|---|---|---|---|
| A01 | **P0** | WebDAV 逻辑路径可与共享根路径或其子目录发生别名，删除、移动、复制可能命中错误目标。 | **实证** `WebDAVPathResolver.swift:30-49`；`WebDAVClient+Delete.swift:23-34`。基准 `https://fixture.invalid/dav/`，`/` 与 `/dav` 同 URL；`/dav/child` 与 `/child` 同 URL。真实加密库路径是否触发须按配置确认，未执行任何真实删除。 | 统一唯一逻辑相对路径语义；服务端绝对 href 单独解析，禁止任意前缀剥离；所有变更拒绝根、同源同目标、非法上移；迁移旧配置须保留原 ID/缓存，加入路径冲突、编码以及真实 DELETE/MOVE 无误删夹具。 |
| A02 | **P1** | S3 上传重定向跨来源发送数据并可能以对方 200 当成功；其他 data 请求也未统一拒绝重定向。 | **实证** `S3StorageClient.swift:44` 默认 `.shared`；`S3StorageClient+Transfers.swift:106-115` 使用 `AsyncUploadProgressDelegate`（无重定向策略）；两个回环服务 307：目标端收到 12 字节合成文件，返回 200，上游接受；本次 Authorization 未转发，不能误称密钥泄漏。 | S3 专用 Session 拒绝所有自动重定向；合法区域重定向必须明确解析/校验目标、重新签名且不自动发送实体。确认最终来源与对象 ETag、内容证明；403、307、308、200 假响应测试。 |
| A03 | **P1** | 编辑连接时，只要协议未变且密码框为空，就回填旧秘密，即使主机、端口、用户名/访问键、TLS 状态已改；可能向不同服务发送旧凭据。 | 静态确认 `AddDriveSheet.swift:136-163`，`DriveStore.swift:116-132`。注释称只用于原端点，但条件仅相同协议；`testConnection` 会用新配置。 | 用完整规范化连接身份比对认证来源；来源/用户/安全传输变化时必须明确输入对应凭据，保全原记录。测试假主机、端口、用户名、TLS 切换，不传输真实密钥。 |
| A04 | **P1** | 凭据库虽 AES-GCM 加密，但密钥由可读取的机器 UUID + 固定字符串 SHA256 派生，不是独立高熵秘密；获得本机 UUID 与 DB 后可派生密钥；无关联数据绑定记录键。 | 静态确认 `SecureEnvelope.swift:37-49,71-95`，`CredentialsDB.swift:104-118`。未读取真实 UUID 或密文。 | 随机生成密钥并放入系统 Keychain/硬件保护的共享密钥存储；版本化密文、绑定记录身份的 AAD；备份优先、可回滚双读迁移，失败不覆盖老密文。跨机备份需用户授权的密钥恢复方案。 |
| A05 | **P1** | SMB/FTP/FTPS/NFS 租约初始阶段或释放阶段断线会遗留锁，长期阻断整个配置命名空间；操作成功但释放失败时上层收到普通失败。 | **实证** `RemoteFilesystemStorageClient+Lease.swift:24-61`：owner 写入故障后锁保留且操作未执行；提交后解锁失败时操作已执行、仍抛异常并留锁。避免自动删除其他客户端租约本身是正确的安全取舍。 | 持久化意图/租约所有权、独立已提交/待清理状态；恢复仅基于可验证 owner 与持久记录，不能按时间盲删他人锁。提供人工核对工具和安全修复流程；故障点包含 MKD 已提交无响应、owner 写入、提交后断开与进程重启。 |
| A06 | **P1** | S3 列表对远端响应缺乏结构与边界验证：合法 XML 但错误结构会被当成空列表或有效目录，错误父目录可被返回；非法数值当 0；未知分页状态当结束。无整体分页/响应大小限额。 | **实证** `S3StorageClient+Listing.swift:55-83`，`S3StorageClient+ListingParser.swift:36-91`：请求 `vault/dir/` 返回 `vault/sibling/a`，仍输出兄弟路径；缺 Key 变空；Size=oops 得 0；IsTruncated=maybe 被当 false。 | 流式 XMLParser 严格验证 root、命名空间、字段、布尔值、大小、直接子代/前缀、重复/分页/页数/字节；全部异常不可作为可信空列表；防止同步误删或隐藏文件。 |
| A07 | **P1** | SMB/FTP/FTPS/NFS 普通目录枚举下载每个文件计算 SHA256；单个不可读大文件导致整个列表失败。Range 同样全量下载再截取；一次上传可能重复下载证明。大目录、弱网、超大文件将卡住、耗流量和磁盘。 | **实证** `RemoteFilesystemStorageClient+Listing.swift:5-18`：两个模拟文件 100+200MB，仅列目录请求 300MB，单文件异常使整个 LIST 失败。`+Transfers.swift:33-61,75-118`；FTP C bridge `CloudDriveCurl.c:61-64` 全操作 180 秒硬超时。 | 分离元数据枚举与变更前版本证明；安全强版本只在具体操作需要时获取，不能拿弱元数据冒充强 ETag。实现协议原生 Range 或声明不支持部分读取；流式哈希、进度、磁盘/并发预算、超时按停滞而非统一传输时长；1000 文件、2GB、断网、磁盘满、取消验收。 |
| A08 | **P1** | Finder 注册失败后仍设置/持久化已挂载，凭据写入失败只记录日志仍继续，用户看到成功但实际无法使用扩展。 | 静态确认 `AppState+ConnectStorage.swift:102-111,128-156`；`AppState+Credentials.swift:11-28`；`FileProviderDomainService.swift:82-114`。 | 保存凭据、写配置、系统域注册、扩展读取确认分阶段事务化；失败保留可恢复状态，UI 不能显示已挂载；重试注册不盲目删除既有域；注入 DB/Keychain、注册超时及 -2004、进程重启。 |
| A09 | **P1** | 连接验证偏重连通性，不能证明操作权限与条件更新能力。S3 检查 bucket 根而非配置 rootPrefix，任何 2xx 都通过；SMB/FTP/NFS 只列目录，勾选专用命名空间就打已验证标记。 | 静态确认 `AddDriveSheet.swift:120-167`；`S3StorageClient+Connection.swift:8-24`；`RemoteFilesystemStorageClient+Connection.swift:5-8`。 | 用能力协商/分级认证（只读、读写、版本条件、原子 rename、锁、Range），新建用户指定的隔离探测对象分别测试与清理，不用真实文件；网盘可读不等于可写。 |
| A10 | **P1** | 部分连接身份与实际远端路径规范化不一致；S3 rootPrefix `a//b` 和 `a/b` 连接 identity 相同，而 S3 对象键保留中间斜杠，去重可覆盖另一个连接记录。嵌套共享根使用各自租约，可能相互写入同一路径但互不协调。 | 静态确认 `StorageConnectionIdentity.swift:6,21`、`S3StorageClient+Paths.swift:11-24`、`DriveStore.swift:83-96` 与 `RemoteFilesystemStorageClient+Lease.swift:27`。 | 协议专用可逆身份、拒绝有歧义路径、检测重叠命名空间。去重不能静默覆盖异源、原凭据不迁移，保持 vault ID；故意同名及不同大小写、多重斜杠、多挂载进程负例。 |
| A11 | **P2** | 传输和同步异常分类不一致；`mayHaveCommitted` 未统一识别通用 `.networkError`、`.indeterminateMutation`，部分已提交但不确定的错误缺少上传证明恢复入口；重试主要沿用百度映射，缺少跨协议抖动和每连接熔断。 | 静态确认 `StorageContentVerification.swift:70-77`、`SyncService+Execution.swift:444-461`、`SyncService+Replay.swift:103-149,246-250`。具体 WAL 恢复路径仍需真实故障注入，不宣称已实际丢失数据。 | 统一 Auth/403、429/503、空间不足、冲突、取消、已发出/已提交/未确定，明确写请求边界；按连接合并退避、Retry-After、随机抖动，未确定不得盲重发；保留待同步记录。 |
| A12 | **P2（潜在、当前未启用）** | 旧本地 WebDAV 夹具注释称 loopback，NWListener 未明确绑定回环且没有鉴权；HTTP 读取缺少头体大小和完整性限制，断流可能仍处理部分 PUT。 | `LocalWebDAVServer.swift:128-153`、`+HTTPInput.swift:9-51`、`+Dispatch.swift:79-104`。生产源码无启用入口，当前本机 28282–28311 未发现 CloudDrive 监听；本地存储协议已禁用，仅测试引用。 | 绑定 127.0.0.1/::1、专用随机会话授权、严格 Content-Length、完整读取/上限、禁止部分 PUT；未来若恢复该协议必须先验收，不开放公网。 |

## 已有安全机制（保留）

- 标准协议白名单，旧百度等原生接口仍禁止激活；配置序列化脱敏，日志中凭据不应打印。
- FTPS 显式 TLS 强制证书和主机名验证、拒绝明文降级、关闭 FTP 重定向且 PASV IP 限制；SMB 强制签名；NFS/SMB 用户态直接客户端避免问题内核挂载；路径特殊字符控制、部分不跟随链接检查、暂存发布、内容校验、租约保全、条件请求、WAL 与负例回归。
- SMB 签名不是 SMB 加密；NFSv3 AUTH_SYS 不是强鉴权；明文 FTP、HTTP WebDAV/S3 必须明确提示仅可信内网或加密隧道，默认优先 HTTPS/FTPS。SMB/FTP/NFS 的远程租约仅保护遵守同一命名空间协作约定的写入者；不能承诺防止不遵守协议的外部客户端覆盖。
- 原生依赖固定 libsmb2 7.0.0、libnfs 8.1.0，官方归档 hash、通用库签名已验；对 libsmb2 公告中的 I/O vector 与 ACL 长度边界抽看当前源码有相应检查（`lib/init.c`、`lib/smb2-data-security-descriptor.c`），并不代表所有 CVE 已扫描。公开参考：https://github.com/sahlberg/libsmb2 ，https://github.com/sahlberg/libnfs 。需完善 SBOM、持续漏洞扫描及版本升级门槛。

## 复验入口与结果

```bash
cd /path/to/CloudDrive
/usr/bin/python3 scripts/audit-storage-boundaries.py
# 当前基线输出 AUDIT findings = 5，故意退出 1；只用临时目录及回环合成测试。
CD_TEST_SANDBOX=1 ./scripts/test-storage-protocols.sh all
./scripts/test.sh
```

诊断使用生产源码片段和最小模拟对象，旨在快速证实行为，并非正式集成替代。修复之后应将负例移植到真实 StorageClient、VFS、签名扩展测试入口；不能仅让诊断脚本转绿。验收建议加上实际 Finder 每协议新建隔离测试库、离线编辑后重启、两客户端并发写与同名库、断流、拒绝权限、凭据轮换、全盘/磁盘满、恢复后核对完整性。所有生产用户文件隔离。先修 A01/A02/A03/A04/A05/A06，再修 A07–A11，最后补 A12 以及依赖扫描；重新 Xcode 编译、同轮全测试、签名、备份旧版本后部署。当前不主动升级或修改用户设置。
