> 历史资料：保留当时的阶段设计和验收记录，不能视为当前版本状态。现行规范见 [协议矩阵](../../architecture/storage-matrix.md) 和 [驱动合同](../../architecture/storage-driver-contract.md)。

# CloudDrive 多协议存储能力与限制矩阵 (Storage Matrix)

> 历史设计及候选测试记录，当前实现、资格与实际验收结果以 [标准存储驱动合同](storage-driver-contract.md) 为准。

当前版本仅启用 WebDAV。百度网盘直连接口因频繁限流已停用，不发起自动授权、轮换、挂载或远程调用。其他历史驱动同样禁用；以下能力矩阵仅为历史设计参考，不代表已启用。

WebDAV 必须配置最终地址（客户端拒绝重定向），更新需要强 ETag，Range 必须得到有效的 206 响应。

---

## 1. 协议能力对比总览

| 能力项 | WebDAV | Amazon S3 / 兼容对象存储 | SMB / Windows 共享 | FTP / FTPS | 本地文件夹 (Local) | 百度网盘 (BaiduPan 直连) |
|---|---|---|---|---|---|---|
| **条件写入 (If-Match)** | ✅ 原生支持 (RFC 4918) | ⚠️ 部分支持 (新版 S3/MinIO) | ❌ 不支持 (需应用层锁) | ❌ 不支持 | ❌ 不支持 (本地代次对比) | ⚠️ 应用层替代 (meta 预探测+合成 ETag 全等比对，不等即 412) |
| **创建防重 (If-None-Match)** | ✅ 原生支持 | ⚠️ 部分支持 (新版 S3) | ❌ 不支持 | ❌ 不支持 | ✅ 原生 (`.withoutOverwriting`) | ⚠️ 应用层替代 (exists 预探测+rtype=2+post-create path 校验) |
| **覆盖写原子性** | ✅ 协议支持 | ✅ 对象覆盖天然原子 | ⚠️ 需同卷临时文件原子替换 | ❌ 覆盖中途失败损坏原文件 | ✅ 原子替换 (`atomic`) | ⚠️ rtype=3 盲覆盖落盘，检测前置在 meta 比对步 |
| **目录移动原子性** | ✅ MOVE 跨目录 | ❌ 无目录实体，需多对象搬迁 | ✅ 原生移动 | ❌ 依赖多级重命名 | ✅ 原生重命名 | ✅ 服务端 filemanager opera=move |
| **目录枚举分页** | ❌ 单次响应 (长列表慢) | ⚠️ 必须处理续页 Token (1000项) | ❌ 流式/缓冲枚举 | ❌ 全量文本解析 | ❌ 本地枚举 | ✅ meta/list 分页 (无续页截断问题) |
| **断点续传 / 范围读 (Range)** | ✅ 支持 (HTTP 206) | ✅ 支持 (HTTP 206) | ✅ 支持 (文件指针 seek) | ⚠️ 依赖 REST 命令 | ✅ 原生支持 | ✅ dlink 支持 Range + precreate 缺片清单 |
| **ETag 强校验** | ✅ 服务端计算 | ✅ MD5 / 分块校验和 | ❌ 依赖 mtime + size 模拟 | ❌ 依赖 mtime + size | ❌ 本地 SHA-256 模拟 | ❌ 无原生强 ETag，合成 ETag `bp-<fs_id>-<size>-<server_mtime>` 方言替代 (秒级分辨率上界) |
| **Cryptomator 格式兼容** | ⭐️ 官方第一级推荐 | ✅ 良好支持 | ✅ 支持 | ⚠️ 兼容性脆弱 | ⭐️ 官方第一级推荐 | ✅ 生产链路 (vault 恒加密) |
| **作为主存储生产推荐** | **推荐** | **推荐** | **可用 (注意挂载边界)** | **只读/实验性 (不推荐写入)** | **推荐** | **⚠️ 维护态 (token 机制已系统修复，稳定性待真实周期验证；暂不建议新用户主力写入)** |

---

## 2. 各协议深入规范与防御要求

### 2.1 WebDAV 协议防御标准

WebDAV 是 CloudDrive 和 Cryptomator 的首选协议，但必须严格遵循 RFC 4918 规范：

1. **条件请求与 412 处理**：
   - 上传修改必须携带 `If-Match: "<base_etag>"`。
   - 新建文件必须携带 `If-None-Match: *`。
   - 收到 `412 Precondition Failed` 时，严禁自动剥离条件头重新无条件覆盖，必须转入冲突分叉流程。
2. **207 Multi-Status 逐项解析**：
   - 批量操作、递归删除或 PROPFIND 返回 `HTTP 207 Multi-Status` 时，必须逐个解析 `<d:response>` 中的 `<d:status>`。
   - 只要有任何一个子项状态不为 `200..299`，必须将该子项记为失败，保留恢复清单，绝对不能仅凭主状态码 207 将整个目录标记为成功。
3. **URL 编码与路径边界**：
   - 服务端返回的 `href` 必须规范化解码，并校验是否处于当前保险库根路径围栏内。
   - 拒绝一切包含 `..`、空段或跨域主机名的 `Destination` 头。
4. **Alist 聚合网盘 WebDAV 适配**：
   - 完美适配 Alist 桥接的百度网盘、夸克、阿里云盘、115、OneDrive、Google Drive 等各色存储源生成的 WebDAV。
   - CloudDrive 在其之上构建 Cryptomator 零知识加密与按需物化下载，实现多网盘在访达中的统一原生管理。

### 2.2 S3 / 对象存储防御标准

对象存储（AWS S3、MinIO、Cloudflare R2 等）以扁平 Key-Value 形式组织数据，无物理目录概念：

1. **强制的分页延续 (Pagination Token Loop)**：
   - AWS S3 `ListObjectsV2` 默认单次最多返回 1,000 个 Key。
   - **防御规范**：必须在 `listDirectory` 中循环检查 `<IsTruncated>true</IsTruncated>`，使用 `<NextContinuationToken>` 持续拉取直至全部加载完毕。
   - **严禁截断判断为删除**：如果分页未遍历完全或中间抛错，禁止将未列出的已有本地记录误判为“已被远端删除”。
2. **目录移动与删除的多阶段检查点**：
   - 在 S3 中移动目录 `dirA/` 到 `dirB/` 实质是：枚举所有 `dirA/*` 对象 $\to$ 逐个 `CopyObject` 到 `dirB/*` $\to$ 逐个 `DeleteObject`。
   - **防御规范**：该流程不具备原子性。必须在本地 SQLite WAL 中登记多阶段检查点。在所有对象均确认复制到 `dirB` 之前，严禁删除 `dirA`。中断后重启必须能根据检查点幂等续做。

### 2.3 SMB / CIFS 共享存储防御标准

1. **挂载点名称冲突隔离**：
   - macOS 默认将共享挂载到 `/Volumes/<shareName>`。若用户添加了两台不同 NAS 上的同名共享 `Data`，系统可能自动挂载为 `/Volumes/Data-1`。
   - **防御规范**：不能以静态 `/Volumes/<share>` 判定挂载。必须生成基于 `host:port:share` 的 SHA-256 哈希命名空间，严格绑定已验证挂载路径，防止跨 NAS 串写。
2. **安全替换防数据丢失**：
   - **严禁**执行“先删除旧文件，再写入新文件”的流程（一旦写入失败，旧文件已丢失）。
   - **防御规范**：始终写入同目录的 `.tmp.<UUID>` 临时文件，执行 `fsync` 确保数据落盘后，调用底层 `replaceItemAtURL` 或 POSIX `rename` 原子替换目标。

### 2.4 FTP / FTPS 协议安全策略

1. **坚决消除错误当空列表 (Fail-Closed)**：
   - 历史代码在 URLSession 失败或解析异常时返回 `[]`，直接引发本地数据库清洗。
   - **防御规范**：网络断开、超时、控制连接断开或解析异常时，必须抛出 `StorageError.networkError`，禁止吞错返回空数组。
2. **定位建议**：
   - 由于 FTP 协议缺乏原子操作、缺少条件写入指令、且时间戳因服务端配置存在时区与秒级精度丢失，**建议将 FTP 设为“只读模式”或明确标记“实验性，不建议作为唯一工作区”**。

### 2.5 本地存储 (Local FileSystem)

1. **APFS 写时复制优化 (CoW Clone)**：
   - 对于本地目录保险库，在生成不可变 Payload 或制作交付副本时，优先调用 `clonefile(2)` 或 APFS Copy-on-Write 机制，实现零磁盘开销和瞬间交付。
2. **符号链接与沙盒逃逸防范**：
   - 检查所有操作的目标路径，必须在配置的本地存储根目录之内；解析符号链接真实路径（`resolvingSymlinksInPath`），拒绝指向根外的符号链接写入。

### 2.6 BaiduPan 直连防御标准

BaiduPan 直连已在存储工厂停用，以下是保留驱动的历史设计参考：

1. **条件写替代契约（meta 预探测 + 合成 ETag）**：
   - 机制一句话：修改上传前经 `meta` 预探测取回远端元数据，与 `expectedETag` 做合成 ETag 字符串全等比对（`BaiduPanStorageClient.swift:340`），不一致即抛出 `serverError(412)`（`:341-344`）。
   - 防御要求：
     - 新建侧经 `exists()` 预探测，目标已存在即抛 412「Target already exists」。
     - `currentETag` 经 `meta` 吞错返回 nil 时 fail-closed 412 化（`:553`），禁止放行盲写。
     - `delete`/`move` 对 nil 容忍放行（`requiresETagForUpdate = false`，AD-121 选项 B fail-safe）。
     - 412 语义命中同步引擎既有冲突分叉通道，引擎零改动。
     - **红线重申**：严禁剥离 `expectedETag` 重新无条件盲写（与本文件 2.1 WebDAV 红线同向）。
2. **rtype 边界（四值）**：
   - 机制一句话：上传 API 的 `rtype` 参数控制重名策略，文件侧按写入模式映射（`BaiduPanAPIClient+Upload.swift:113`）。
   - 防御要求：
     - 新建=2：内容相同幂等成功；不同则服务端改名，经 post-create path 校验检出→412。
     - 覆盖=3：唯一物理落盘手段，**非检测依据**，检测前置在 meta 比对步。
     - 文件夹=0（`createFolder` 默认值，`BaiduPanAPIClient.swift:564`）；errno=-8「已存在」按幂等成功处理。
     - rtype=1 全链路禁用：静默改名同步引擎无法察觉；显式实参已删（`BaiduPanStorageClient.swift:364` 注记）。
3. **三套错误字段分流（四-kind 白名单）**：
   - 机制一句话：不同端点返回异构错误字段，统一经 `BaiduPanEndpointKind` 白名单分流解析（`BaiduPanSupport.swift:189-194`）。
   - 防御要求：
     - `.standard` = `errno`/`errmsg`/`show_msg`（主流端点在用）。
     - `.locateUpload` = `error_code`/`error_msg`（分片上传定位端点）。
     - `.iot`/`.unisearch` = `error_no`/`newno`（未用；命中即 fatal 断言，防静默吞错）。
     - errno 四级分类映射本文 §3 既有 Fatal/Conflict/Transient/NotFound 四类，不另起分类体系：Conflict412 两码 = -8/31061（`:221-222`）；token 过期四码 = -6/20016/20017/31045 触发自动刷新（`:167-180`）。
4. **频控档位（vip_type 三档）**：
   - 机制一句话：`BaiduPanTier` 按账号 vip_type 运行时解析档位（`BaiduPanSupport.swift:30-32/:39-41`）。
   - 防御要求：
     - 分片大小：standard=4MB / vip=16MB / svip=32MB。
     - 单文件上限：standard=4GB / vip=10GB / svip=20GB。
     - 超限 errno（31364/31365）触发重取 vip_type 降档重试，上限=1。
     - 回收站保留：10/10/180 天。

> 机制定稿详见 design/REQ001-A.3.2.md（写前一致性策略设计）。

#### 已知限制

- **DEF-202**（已修）：合成 ETag 组装处 `mtime == 0` 守卫已落地（`BaiduPanAPIClient+Upload.swift:398-400`，fail-closed 500 拒收垃圾 ETag `bp-<fs_id>-<size>-0`，与 fs_id 守卫同范式）。
- **DEF-187**（已修）：存量 UNQUOTED etag 行在 modify/delete/move/copy 路径的误触发一次性冲突分叉已修复——比对改经 `BaiduPanSyntheticETag.revisionMatches` 引号归一化（`BaiduPanSupport.swift`，剥一层首尾引号后 inner 全等），QUOTED/UNQUOTED 同一版本判定相等、真冲突仍检出；回归 `BaiduPanSyntheticETagRegression.swift` T-13~T-15。
- **W-1**（固有局限）：meta 预探测→create 非原子（TOCTOU），第三方在窗口内写入则 meta 比对所见为旧值；create 侧已由 rtype=2 + post-create path 校验收敛，modify 侧窗口不可消除、只能文档化。
- **W-2**（固有局限）：`server_mtime` 秒级分辨率，同秒并发修改不可检测（Baidu API 固有上界，物理不可消除）。

---

## 3. 错误分类与重试策略 (Error Handling & Backoff)

为确保存储层不会因为短暂网络波动或服务端限流导致同步队列死锁，统一实施分层错误分类：

```mermaid
flowchart TD
    Err[捕获 StorageError] --> Check{错误类型判断}

    Check -->|401/403/签名错误| Fatal[不可恢复错误 Fatal]
    Check -->|412 Precondition Failed| Conflict[版本冲突 Conflict]
    Check -->|网络瞬断 / 超时 / 500 / 502 / 503| Transient[临时错误 Transient]
    Check -->|404 Not Found| NotFound[对象不存在 NotFound]

    Fatal --> ActionFatal[暂停当前 Vault 队列，发出通知要求用户重新认证]
    Conflict --> ActionConflict[保留本地 Payload，进入冲突分叉处理，绝不丢弃]
    Transient --> ActionTransient[计算指数退避时间: min(300, 2^attempt) 秒，等待唤醒重试]
    NotFound --> ActionNotFound[核对本地删除意图或更新本地状态为已删除]
```

- **重试上限原则**：
  - 临时性网络错误（Transient）**绝不设置“超过 3 次就彻底删除任务”** 的规则。
  - 任务只能在失败后挂起（Suspended / Blocked）并保留完整的 Payload，等待网络状态恢复或用户手动点击“全部重试”。
