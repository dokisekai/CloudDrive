> 历史资料：保留当时的阶段设计和验收记录，不能视为当前版本状态。现行规范见 [协议矩阵](../../architecture/storage-matrix.md) 和 [驱动合同](../../architecture/storage-driver-contract.md)。

# 通用存储驱动层：协议合同与独立验收

## 架构与边界

CloudDrive 上层面向 `StorageClient`，而不是 NAS 品牌、云盘厂商或特定服务器。
Finder、加密格式、VFS、缓存与同步都消费统一接口及显式能力；
驱动内部才处理身份验证、路径、错误、协议命令、读写及版本语义。
不在上层新增 SMB/FTP/NFS 特判来掩盖驱动缺陷。

- WebDAV：HTTP DAV、版本条件与传输。
- S3：对象存储及条件 PUT，独立于厂商。
- SMB：macOS NetFS 挂载及共享文件语义。
- FTP/FTPS：系统 libcurl，MLSD、STOR/RETR、RNFR/RNTO；
  FTPS 必须校验服务端证书且不允许静默降级。
- NFS：候选 macOS NFS 已挂载导出适配器，必须核验真实挂载类型、
  来源及挂载边界，不把普通文件夹当作 NFS。
- SFTP：待独立 SSH 主机密钥验证、协议驱动及合同验收。
- 百度网盘等私有第三方接口：不进入标准协议发布范围。

## 统一语义

1. 不同后端、账号、库 ID 互相隔离；不能用名称猜测路径或身份。
2. 区别不存在、认证失败、权限拒绝、网络错误和不确定写入；
   不能把失败转换为成功或空列表。
3. 创建不能覆盖已有数据；条件更新、移动和删除先校验强版本；
   上传成功必须有完整内容验证。传输中断不得发布半文件。
4. 路径非法、保留内部名及路径逃逸应拒绝。服务器错误需原样归类，
   日志不得暴露凭据。
5. 各驱动的能力与限制必须显式暴露；不能宣称无法保证的原子性、
   断点续传或服务端复制。
6. 加密文件和目录需由独立读者复验，而不只是内部缓存显示正确。

### 不同协议的原子性边界

SMB/NFS/FTP 使用专用、仅有遵循同一锁协议的 CloudDrive 客户端写入的
目录时，可采用服务端原子 mkdir 租约、唯一暂存对象、更新前强版本核验。
未知或崩溃遗留的锁不能自动删除。FTP 服务还必须拒绝重复 MKD：
遇到幂等成功的服务器应拒绝启用该写入方式。
这不能保证与任意第三方写入者之间的 CAS，也不能自动开启普通共享写入。
驱动默认不启用该写入，正式启用前须完成明确的配置与验收。
NFS 使用系统挂载不是当前已实现的直接无挂载连接功能。

## 一键合同测试

```sh
./scripts/test-nas-protocols.sh smb
./scripts/test-nas-protocols.sh ftp
./scripts/test-nas-protocols.sh ftps
./scripts/test-nas-protocols.sh nfs
./scripts/test-nas-protocols.sh s3
./scripts/test-nas-protocols.sh all
```

测试依赖 Swift、Docker（Samba）、rclone（S3/NFS）、Python3
（独立虚拟环境 pyftpdlib/pyOpenSSL）与 openssl（FTPS 临时测试证书）。
夹具仅绑定 loopback、使用临时合成数据及合成凭据，不连接真实库。
统一测试报告默认 `.build/nas-protocol-report.log`；环境变量
`CD_NAS_REPORT` 可指定外部报告。失败返回非零；未能建立 NFS 夹具
也必须返回非零，不允许把跳过视为通过。结束时只清理本次夹具。
生产资格还需要完整可靠性回归、真实使用路径/Finder、独立客户端、
取消/断线恢复、大文件与性能等验证。测试候选不能自动晋升为生产驱动。

## 2026-12-22 14:44 阶段结果

同一轮真实隔离服务合同测试结果：S3 16/16；SMB 18/18；
FTP 16/16；显式 FTPS 18/18（含明文拒绝及不可信证书拒绝）；
NFS 普通本地目录拒绝通过，NFS 真实挂载校验未通过。
原因已定位为 Foundation 路径表示将 /private/tmp 归一化为 /tmp，
而 getmntinfo 返回 /private/tmp；正在用相同的真实挂载校验复测。
这些数字是驱动合同测试，不等于完整生产验收。

NFS 路径归一化复测后实际进入了原生 mkdir；rclone NFS 测试服务器创建目录后却
未结束内核 mkdir 调用（对专用测试进程采样确认）。已停止该合成夹具，
这不是 NFS 写入资格通过。需要换独立 NFS 服务器并验证软超时/断线，
或者采用 libnfs 等用户态网络客户端避免原生硬挂载无法及时取消的问题。

## 2026-12-22 14:53 统一抽象层复验

采用独立的 `RemoteFilesystemStorageClient` 公共文件事务层，FTP/FTPS
只实现 libcurl 传输命令，NFS 使用独立 C 桥接直连 libnfs，不需要系统挂载、
rclone 或 NAS 厂牌。SMB 使用系统 NetFS 验证共享身份；S3/WebDAV 仍有独立原生实现。

隔离测试同轮结果：

| 驱动 | 通过 | 实际服务 |
|---|---:|---|
| WebDAV | 31/31 | 本地回环真实 HTTP DAV |
| S3 | 16/16 | rclone S3 |
| SMB | 18/18 | Samba |
| FTP | 16/16 | pyftpdlib |
| FTPS | 18/18 | pyftpdlib TLS（证书校验和明文拒绝） |
| NFS | 16/16 | UNFS3，libnfs 用户态直连 |
| NFS 普通本地目录错误拒绝 | 1/1 | 负例 |

总计 116 项实测通过；旧可靠性全量回归亦通过（在第二阶段重构前）。

一键入口名称已改为品牌无关的
`./scripts/test-storage-protocols.sh [webdav|smb|ftp|ftps|nfs|s3|all]`。
旧 `test-nas-protocols.sh` 仅是兼容转发。每项均建立独立合成服务器与临时账号，
真实 NAS 或网盘不参与。

NFS 依赖以官方 libnfs 8.1.0 固定源码构建：
https://github.com/sahlberg/libnfs/releases/tag/libnfs-8.1.0
归档 SHA256 `7a8c39bed7678b84ac0ab4607b64b5ce44e14c1bbe463cc072314ff4e75754ae`。
`scripts/prepare-direct-nfs-dependency.sh` 在项目构建缓存内构建；
`scripts/build-direct-nfs-bridge.sh` 生成独立动态库、LGPL 许可文件。
不要求系统安装 Homebrew libnfs，也不修改 macOS NFS 配置。
用户态 NFSv3 已实测；NFSv4、Kerberos、RPC TLS 仍须单独验收。
NFS AUTH_SYS 与明文 FTP 只能用于可信内网/安全隧道；生产入口必须说明。
正式 App 和 File Provider 应分别验证签名、动态库装载以及授权配置，
不能直接将测试库路径暴露给用户配置。

## 2026-12-22 15:02 深层验收第一轮

在 116 项基础测试之外，加入对每种后端完全相同的六文件双客户端、
多级目录、空目录、空文件、超过 1 MB 文件、中文和特殊字符、整目录
复制删除、加密多级目录及独立读者解密测试。S3、FTP、FTPS、NFS
该轮深测均通过。SMB 整目录复制的自有暂存对象出现一次版本读回异常；
WebDAV 该轮 8 项失败，发现本地 DAV 服务对 GET If-Match、COPY/MOVE
Overwrite:F、PROPFIND 文件名 URL/XML 编码及未知库标识隔离的遗漏，
同时 StorageClient WebDAV 未实现远端文件探测。
逐项修复之后进行复测，不把原始 116 项绿视为深层验收完成。
S3 目录是对象前缀，复制/移动/删除通过每个对象条件操作实现，不能
声称整个目录原子提交；失败需协调已完成成员、保留目标或剩余源。
SMB/FTP/FTPS/NFS 目录操作在显式专用协作目录租约内先暂存、再发布，
失败保留可能的自有残留供恢复，不自动删除其他客户端的数据。

## 2026-12-22 15:22 真实保险库及直连 SMB 验收

共同驱动深测首轮 245/245，通过旧 WebDAV 专项 31/31；加入真实
Format 8 VFS 创建、错误密码、独立实例解锁、根目录与子目录内多文件
加密写入、远端读取解密逐字节比对、文件与非空目录移除后，六类共
289/289（含注册和负例）。该轮 SMB 仍使用系统挂载，不能视为发布验收。
签名的 macOS App Sandbox 实测发现 NetFS 虽能挂载，写入却被沙盒拒绝。
因此正式 SMB 已改为用户态直连 libsmb2 7.0.0，不再依赖系统挂载。

| 验收 | 结果 |
|---|---:|
| FTP | 47/47 |
| FTPS（显式 TLS） | 49/49 |
| NFSv3（含拒绝普通本地目录负例） | 48/48 |
| S3 | 47/47 |
| WebDAV | 47/47 |
| 旧 WebDAV 专项 | 31/31 |
| SMB2/3 直连（替换系统挂载实现后的单协议复验） | 51/51 |
| 直连 SMB 签名沙盒读写、移动、替换、删除 | PASS |

SMB 直连使用官方源码 https://github.com/sahlberg/libsmb2/tree/v7.0.0
（SHA256 `494c238c7b067781d5ceaa89bb588add88d3e6ad3733fb1f65d296ac23fc5590`），
强制签名，支持独立域名/用户/密码参数；原生桥限于 SMB2/3，增加明确覆盖
和禁止覆盖两类重命名以及不跟随符号链接的保护。不使用真实共享账号测试。
NFS 与 SMB 的原生动态依赖均构建为 arm64+x86_64 通用库；分发包将包含
相同签名 Team 的动态库、许可证、固定源码归档及本项目 SMB 补丁。

默认一键测试包含共同深层驱动及独立 VFS 加密验收。
`CD_TEST_SANDBOX=1 ./scripts/test-storage-protocols.sh all` 使用独立签名
App Sandbox 测试容器，绝不读取生产 App Group；无需真实 NAS。
`./scripts/test.sh` 保留已有完整回归。未通过正式 App 编译、签名及部署验收前，
不得宣称 Finder 整体可用。NFSv4、隐式 FTPS、SFTP、其他未实现协议不在本轮已验收范围。

## 2026-12-22 15:29 最终签名沙盒复验（同轮）

实际 Apple Development 签名的隔离 App Sandbox，真实服务器与真正
Format 8 加密库全流程；独立沙盒无生产 App Group，未读取真实用户数据。
完整 `./scripts/test.sh` 报告 `All reliability regressions passed`；
`CD_TEST_SANDBOX=1 ./scripts/test-storage-protocols.sh all` 返回 0：

| 协议 | 实测通过 |
|---|---:|
| WebDAV | 47/47 |
| S3 | 47/47 |
| SMB2/3 直连（含外部租约物理保全） | 51/51 |
| FTP | 47/47 |
| 显式 FTPS（含 TLS 负例） | 49/49 |
| NFSv3（含本地路径拒绝） | 48/48 |
| 统一注册/配置隔离 | 2/2 |
| 总计 | 291/291 |
| 旧 WebDAV 真实服务专项 | 31/31 |

所有协议共同覆盖创建、列目录、文件/目录复制、移动、删除、并发多文件、
空/大文件、特殊名称、Range、取消、权限与错误凭据、旧版本拒绝、
真实保险库创建、错误密码拒绝、独立解锁后的密文读取与逐字节解密、
多级非空目录删除。沙盒测试中没有真实生产 Finder 域，不能将其
等同于已安装的 Finder 扩展实际访问；发布后需验证正式扩展注册。

## 2026-12-22 15:34 正式发行与 测试 Mac 部署

1.1 / build 2 正式 Xcode Release 通用构建通过；主 App、Finder 扩展及四个
原生 dylib 均含 arm64 与 x86_64，且正确开发证书 Team 签名，严格签名校验及 ZIP 完整性校验通过。
发行包 `build/CloudDrive-macOS-Release.zip`（SHA256
`e198748e1159139f1d2003cae918c48d58e7fd8bde14bddda64bffeadfb6ed9e`）。

测试 Mac 已安装 1.1，新 App 与扩展进程均运行，系统发现唯一 1.1 扩展。
升级之前 UI 报告正在传输 0，保留出现的一条待处理记录；未清理任何生产
App Group、缓存、数据库、凭据、历史库或同步队列。原程序保存到
`build/rollback/` 的 1.0 ZIP 及不可启动后缀副本。新版实际界面展示既有
WebDAV 库仍挂载、目录 18 项可见，百度直连停用说明明确展示。

本轮六协议端到端结果来自合成真实服务和签名沙盒，不能替代每种第三方
真实服务器上的 Finder 实际操作验证。旧弃用系统 NFS 挂载夹具已无实际挂载；
两个早期测试进程仍为内核等待态，未影响当前直连 NFS 验收，留待正常重启释放。

## build18: Unified transfer and random-read capability contract

The abstract `StorageCapabilities` distinguishes independent, version-pinned random
reads (`supportsRandomAccessDownload`) from complete-object verified segmented
assembly (`supportsVerifiedSegmentedDownload`). Older serialized capability
documents decode with verified assembly disabled.

| Standard protocol | Streaming upload progress | Streaming download progress | Independent random read | Verified segmented complete download | Persistent multipart upload |
| --- | --- | --- | --- | --- | --- |
| WebDAV | Yes | Yes | Conditional HTTP Range; fallback on explicit unsupported | Range requests may retry independently | Not implemented |
| S3 | Yes | Yes | Conditional signed Range; fallback on explicit unsupported | Range requests may retry independently | Not implemented |
| SMB | Yes | Yes | Verified full snapshot fallback | Native offset reads + complete pinned SHA-256 | Not implemented |
| NFS | Yes | Yes | Verified full snapshot fallback | Native offset reads + complete pinned SHA-256 | Not implemented |
| FTP | Yes | Yes | Verified full snapshot fallback | Binary REST + complete pinned SHA-256 | Not implemented |
| FTPS | Yes | Yes | Verified full snapshot fallback | TLS binary REST + complete pinned SHA-256 | Not implemented |

The native offset/REST capability is conditional at runtime, not permission to
publish unverified random bytes. Without a known whole-object digest, or when
offset reads are explicitly unsupported, the common layer reads one complete
snapshot. Stale, malformed, unauthorized or mixed-version results fail rather
than falling back as success. Finder uses the same abstraction and owns local
file residency; unsupported independent ranges use a single verified full hydration
per request. Completed progress requires the driver's actual receipt/verification.

Acceptance (isolated real services only): 319 protocol checks passed, zero
failures, including independent encrypted VFS cross-chunk and disjoint reads on
all six protocols; 12 large-file upload/download and abstract random-read checks
passed; WebDAV live 31/31, slow HTTP upload, exact S3/WebDAV ranges, FTP/FTPS REST,
SMB/NFS native offset faults, shared assembly and Finder range/state regressions
passed. One command repeats the complete check:
`scripts/test-transfer-contract.sh`. It never opens configured user vaults.


### 已同步加密目录删除的物理证明（build 43）

六种正式标准驱动声明 `requiresVerifiedDirectoryDeleteAdmission=true`。默认模式在现有命名空间租约内核验加密目录指针、目录备份、完整物理成员与强版本，在接受已同步目录删除前补齐冷/部分本地索引。未知物理成员、版本变化、无效身份或未完整核验均不得进入破坏性删除；正在上传、移动的子项仍使用既有依赖/回执保护。历史非物理模拟适配器的默认 false 不代表正式协议可以绕过此门槛；新增标准驱动必须明确实现该合同并通过 `StandardProtocolVFSProbe.swift` 中真实冷目录、部分索引、未知成员和版本变化的正反用例，方可纳入发布验收。详见[build 43 实测报告](../archive/acceptance/build43-six-protocol-cold-directory-acceptance.md)。
