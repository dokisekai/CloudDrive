# CloudDrive 系统架构与设计蓝图 (System Architecture)

> **Native macOS File Provider for Cryptomator + WebDAV — encrypted files appear directly in Finder and download only when opened. Free and open source.**  
> 🔗 **GitHub**: [https://github.com/dokisekai/CloudDrive](https://github.com/dokisekai/CloudDrive)

CloudDrive 是专为 macOS 设计的原生云存储客户端，基于 Apple File Provider 现代框架（`NSFileProviderReplicatedExtension`）实现与访达 (Finder) 的原生无缝集成。加密文件直接在访达中显示，无需下载整库，按需流式读取，并 100% 完全兼容 Cryptomator 官方端到端零知识加密格式。可搭配 Alist 聚合挂载数十种网盘。

---

## 1. 架构总览与进程拓扑

系统由两个核心运行中进程组成，通过 macOS App Group 共享沙盒与 Keychain 协作：

```mermaid
graph TB
    subgraph HostSystem["macOS 系统与用户层"]
        Finder["macOS Finder / 访达"]
        UserUI["用户交互 (菜单栏 / 设置窗口)"]
    end

    subgraph AppProcess["主应用进程 (CloudDrive.app)"]
        UI["SwiftUI 界面 (AppState)"]
        VaultMgr["保险库生命周期管理器 (VaultLifecycleService)"]
        LocalDAV["本地 WebDAV 桥接 (LocalWebDAVServer - 可选)"]
    end

    subgraph ExtensionProcess["扩展进程 (CloudDriveFileProvider.appex)"]
        FP["FileProviderExtension (NSFileProviderReplicatedExtension)"]
        Enumerator["FileProviderEnumerator (增量枚举)"]
        SyncEngine["同步引擎 (SyncService + WAL)"]
        CacheMgr["缓存管理器 (CacheService + Leases)"]
    end

    subgraph SharedData["共享沙盒 (App Group: group.net.aabg.CloudDrive)"]
        SharedDB[("权威 SQLite 数据库 (WAL 模式)")]
        PayloadDir["不可变 Payload 磁盘暂存区"]
        CacheDir["只读物理缓存目录"]
        AppGroupDefaults["轻量共享配置 (仅非敏感)"]
    end

    subgraph SecurityBoundary["安全与硬件边界"]
        Keychain["macOS Data Protection Keychain (共享访问组)"]
        SecureEnclave["主密钥保护 / JWT 验签"]
    end

    subgraph RemoteEndpoints["远端云端存储后端"]
        WebDAV["WebDAV 服务器 (Nextcloud/坚果云/自建)"]
        S3["Amazon S3 / MinIO / Cloudflare R2"]
        SMB["NAS / Windows 共享 (SMB)"]
        FTP["FTP / FTPS 服务器"]
        LocalDisk["本地磁盘文件夹"]
    end

    UserUI --> UI
    UI --> VaultMgr
    VaultMgr --> Keychain
    VaultMgr --> FP

    Finder <-->|系统 XPC / 物化调用| FP
    FP --> Enumerator
    FP --> SyncEngine
    FP --> CacheMgr

    SyncEngine <--> SharedDB
    SyncEngine <--> PayloadDir
    CacheMgr <--> CacheDir
    CacheMgr <--> SharedDB

    SyncEngine -->|网络请求| RemoteEndpoints
```

---

## 2. 核心模块与代码职责

源码按严格的模块化原则组织在 `Sources/` 目录下：

### 2.1 模块分层与 Target 职责
源码遵循高内聚、低耦合的分层架构，各 Target 职责清晰明确：

| 层级 | Target 名称 | 职责说明 |
| :--- | :--- | :--- |
| **基础支撑层** | `CloudDriveContracts` | 核心领域协议接口、数据契约、VFS 抽象定义与只读常量 |
| | `CloudDriveSupport` | 基础日志系统 (`Logger`)、沙盒路径布局 (`CloudDrivePaths`)、全局偏好设置 (`AppSettings`) |
| **持久化与安全** | `CloudDrivePersistence` | SQLite WAL 权威数据库连接、表结构迁移与 Repository 数据访问仓库 |
| | `CloudDriveSecurity` | macOS Data Protection Keychain 证书/密钥持久化与系统沙盒安全边界 |
| **加密与格式** | `CloudDriveCrypto` | Cryptomator 兼容的客户端端到端加密驱动 (AES-256-GCM + Scrypt) |
| | `CloudDriveVaultFormat` | 保险库磁盘布局格式计算与密钥载荷管理 |
| **存储适配层** | `CloudDriveStorage` | 多协议底层网络驱动：**WebDAV** (生产就绪) 以及 S3 / SMB / FTP / Local (演进中) |
| **核心业务层** | `CloudDriveCache` | 物理磁盘两级缓存、不可变 Payload 暂存管理、Cache 租约与 LRU 智能驱逐引擎 |
| | `CloudDriveRecovery` | 回收站存储管理、软删除墓碑生命周期维护与安全恢复机制 |
| | `CloudDriveVFS` | 虚拟文件系统操作路由、DirectMapping 直连映射与加密文件系统映射 |
| | `CloudDriveSync` | 权威同步引擎：不可变代次调度、ETag 条件请求、冲突分叉与故障重试状态机 |
| | `CloudDrivePreview` | 文件缩略图与 QuickLook 预览生成适配 |
| | `CloudDriveSystem` | 系统底层桥接、错误转换与 FileProvider 统一域服务 |
| | `CloudDriveCore` | 保险库生命周期管理 (`VaultLifecycleService`) 与对外统一门面 |
| **宿主应用层** | `CloudDrive` (App) | SwiftUI 主应用、状态栏常驻菜单、保险库创建与配置向导界面 |
| | `CloudDriveFileProvider` | Apple File Provider 现代扩展 (`NSFileProviderReplicatedExtension`)，负责 Finder 无缝接入 |

---

## 3. 设计文档体系索引

为了保证架构严谨性与数据绝对安全，请参考以下专项设计文档：

1. **[使用与操作指南](../guides/usage-guide.en.md)** (`docs/guides/usage-guide.en.md`)
   - 快速构建安装、WebDAV 接入、Cryptomator 保险库挂载步骤。
   - Finder 原生按需下载、空间释放与常见问题排查 (FAQ)。
2. **[数据安全审查与风险登记表](data-safety-review.md)** (`docs/architecture/data-safety-review.md`)
   - 梳理 S01~S26 项高危数据风险点。
   - 确立“不丢数据、不盲删、不盲覆盖、错误必抛”的核心安全红线。
   - 包含必须通过的 14 项故障注入与极端并发验收矩阵。
3. **[同步内核与状态机规范](sync-specification.md)** (`docs/architecture/sync-specification.md`)
   - 完整状态转换机图 (State Machine)。
   - 权威 SQLite 表结构 DDL（WAL 表、对象代次表、墓碑表、缓存租约表、变更日志表）。
   - 新建/修改/删除的因果提交顺序与冲突自动分叉协议。
4. **[多协议存储能力与限制矩阵](storage-matrix.md)** (`docs/architecture/storage-matrix.md`)
   - WebDAV、S3、SMB、FTP、Local 的条件请求、原子替换、分页枚举能力横向对比。
   - 各存储协议的防护边界与设计权衡。
5. **[模块化架构拆分方案](../archive/plans/modularization-plan.md)** (`docs/archive/plans/modularization-plan.md`)
   - 分层 Target 拓扑依赖设计与演进历程。

---

## 4. 构建、激活与分发

- 日常开发：Xcode 直接 Run，加载现有扩展，执行与改动对应的测试。见 [开发索引](../development/README.md)。
- 自动化在隔离测试夹具运行；全量发布门禁以 [测试索引](../testing/README.md) 为准。
- 首次安装：完整解压已签名 ZIP 后运行 `bash activate.sh`，由 macOS 正常信任检查决定授权；无须本机重新签名。
- 安全升级：`bash activate.sh --upgrade`，签名、身份、数据库、待同步状态通过才替换。
- 发布：显式递增 build，`CLOUDDRIVE_PACKAGE_BUILD_NUMBER=<new-number> bash scripts/package.sh Release`，通用 ARM64/Intel 签名包与验证证据并存。未公证开发签名不保证所有第三方 Mac 启动。
