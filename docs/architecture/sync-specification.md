# CloudDrive 同步内核与状态机规范 (Sync Specification)

本规范记录 CloudDrive 同步状态、事务、回执和恢复设计。历史候选项与 DDL 示例不得替代当前源码：数据库 schema 以 SyncDatabaseSchema 实现和当前迁移测试为准；当前验证见 [build50 验收](../testing/v0.2.0-build50-validation.md)。

---

## 1. 核心设计原则与数据保证

1. **不可变代次 (Immutable Generations)**：
   每次本地修改必须生成全局唯一的 `generation_id`（UUIDv4），并将文件写入独立路径 `Payloads/<vaultId>/<generation_id>`。严禁直接在共享缓存文件上做增量修改，防止在途上传与并发编辑冲突。
2. **先落盘、再登记、后确认 (Write-Ahead Staging & Commit)**：
   在向 Finder 确认保存成功（调用 completionHandler）之前，必须依次完成：① 临时 Payload 可靠落盘（带 fsync）；② SQLite WAL 事务写入（关联代次与操作意图）。绝不依靠内存队列或尚未持久化的 JSON。
3. **租约与脏数据保护 (Cache Leases & Dirty Protection)**：
   所有未上传（Dirty）、正在交付、或处于活动编辑状态的文件，由 `cache_leases` 锁定。LRU 驱逐策略**绝对禁止**清理持有活跃租约或未确认远端代次的文件。
4. **前置条件与冲突分叉 (Conditional Writes & Conflict Forking)**：
   远端写入必须携带条件头：新建使用 `If-None-Match: *`，修改使用 `If-Match: <baseETag>`。当服务端返回 412 Precondition Failed 时，绝不盲目覆盖，自动保留本地修改为冲突副本并向用户提供决议分支。
5. **墓碑与删除（Tombstones & Delete）**：**（O-07 删除语义简化令 2026-12-08：取消本地恢复副本+30 天保留，墓碑仅保留防复活最小元数据）**
   本地或远端删除时先建立持久墓碑（Tombstone，最小防复活元数据：object_id/remote_path/deleted_at/remote_confirmed）。**不保留本地恢复副本**（O-07：Cryptomator 原生语义，删除即删除）。未向远端提交成功前，底层物理路径与父子映射完整保留。

---

## 2. 同步状态机 (State Machine)

### 2.1 状态流转图

```mermaid
stateDiagram-v2
    [*] --> CloudOnly: 远端枚举/元数据创建
    CloudOnly --> Downloading: 用户打开/Finder物化请求
    Downloading --> CloudOnly: 下载取消/失败
    Downloading --> Synced: 下载完成并校验通过

    Synced --> Staging: Finder触发写入/本地创建
    CloudOnly --> Staging: 离线新建文件
    
    Staging --> LocalCommitted: Payload落盘+WAL事务登记
    LocalCommitted --> Sending: 调度器获取锁开始网络传输

    Sending --> Synced: 条件请求成功(200/201/204)+代次确认
    Sending --> Conflict: 412 Precondition Failed / 版本竞争
    Sending --> RetryWait: 网络瞬断/5xx超时 (指数退避)
    RetryWait --> Sending: 到达重试时间/网络恢复

    Conflict --> LocalCommitted: 用户解决冲突(保留本地作为新版本)
    Conflict --> Synced: 用户解决冲突(放弃本地/接受远端)

    Synced --> PendingDelete: 用户触发删除
    LocalCommitted --> PendingDelete: 未同步修改被删除
    PendingDelete --> Deleted: 远端确认删除+墓碑归档
    Deleted --> [*]: 远端确认后归档物理清理（O-07：无 30 天窗口）

    Synced --> Evicted: 磁盘紧张LRU淘汰(仅限已同步清洁文件)
    Evicted --> CloudOnly: 释放物理缓存转为云端占位
```

### 2.2 状态定义与语义约束表

| 状态枚举 | 物理缓存是否存在 | 本地有未同步修改 (Dirty) | 驱逐保护 (Lease) | Finder 显示语义 | 说明 |
|---|---|---|---|---|---|
| `.cloudOnly` | 否 | 否 | 无 | ☁️ 云端占位 | 仅有元数据，无本地物理文件。 |
| `.downloading` | 部分 | 否 | 读租约 | ⏳ 下载中进度条 | 临时文件下载中，未原子发布至缓存。 |
| `.synced` | 是 | 否 | 可配置 Pin | ✅ 已同步 | 本地内容与远端最新 ETag 完全一致。 |
| `.staging` | 临时 | 是 | 写租约 | ⏳ 保存中 | 正在由 Finder 写入临时目录，尚未落盘。 |
| `.localCommitted` | 是 (Payload) | 是 | 强租约 (禁止驱逐) | ⏳ 等待上传 | 本地事务已确认，等待网络发送。 |
| `.sending` | 是 (Payload) | 是 | 强租约 (禁止驱逐) | ⬆️ 正在上传 | 网络传输正在进行，持有执行锁。 |
| `.conflict` | 是 (双方副本) | 是 | 强租约 | ⚠️ 冲突待决 | 412 或双向修改分叉，等待用户解决。 |
| `.pendingDelete` | 否 (转入隔离区) | 是 (删除意图) | 墓碑保护 | 🗑️ 等待删除 | 远端尚未删除，本地已进入待删墓碑。 |
| `.deleted` | 否 | 否 | 历史归档 | 不显示 | 远端已删，墓碑仅保留防复活最小元数据（无恢复副本，O-07）。 |

---

## 3. 权威 SQLite 数据库架构 (DDL)

每个 Vault 在独立路径拥有自己的权威 SQLite 数据库：`Vaults/<vaultId>/sync_v2.db`。采用 SQLite WAL 模式保证并发读写安全性。

```sql
-- 开启 WAL 模式与外键约束
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA foreign_keys = ON;

-- 1. 对象核心元数据表 (Items Metadata)
CREATE TABLE IF NOT EXISTS sync_items (
    vault_id            TEXT NOT NULL,
    object_id           TEXT NOT NULL,              -- 稳定逻辑 ID (UUIDv4)
    parent_id           TEXT,                       -- 父目录 object_id (根目录为 NULL)
    name                TEXT NOT NULL,              -- 显示名称
    is_directory        INTEGER NOT NULL DEFAULT 0,
    size                INTEGER NOT NULL DEFAULT 0,
    etag                TEXT,                       -- 远端确认的强 ETag
    remote_path         TEXT NOT NULL,              -- 远端物理路径/密文路径
    local_modified_at   REAL NOT NULL,              -- 本地修改时间戳 (Unix Epoch)
    remote_modified_at  REAL,                       -- 远端修改时间戳
    sync_status         TEXT NOT NULL,              -- 当前状态 (见 2.2 节枚举)
    pin_policy          TEXT NOT NULL DEFAULT 'automatic', -- 'automatic', 'pinned', 'inherited'（AD-46 R-4 注记：当前实现中本列为死列恒 'automatic'，pin 事实源=CacheMetadataStore 的 cache_metadata.policy；本列保留供未来双写或移除裁决）
    current_generation  TEXT,                       -- 当前活跃本地代次 ID
    created_at          REAL NOT NULL,
    updated_at          REAL NOT NULL,
    PRIMARY KEY (vault_id, object_id),
    FOREIGN KEY (vault_id, parent_id) REFERENCES sync_items(vault_id, object_id) ON DELETE RESTRICT
);

CREATE INDEX IF NOT EXISTS idx_sync_items_parent ON sync_items(vault_id, parent_id);
CREATE INDEX IF NOT EXISTS idx_sync_items_status ON sync_items(vault_id, sync_status);
CREATE INDEX IF NOT EXISTS idx_sync_items_remotepath ON sync_items(vault_id, remote_path);

-- 2. 事务操作日志表 (Write-Ahead Operation WAL)
CREATE TABLE IF NOT EXISTS sync_operations_wal (
    operation_id        TEXT PRIMARY KEY,           -- 操作唯一 ID (UUIDv4)
    vault_id            TEXT NOT NULL,
    object_id           TEXT NOT NULL,              -- 关联的对象 ID
    parent_id           TEXT,
    operation_type      TEXT NOT NULL,              -- 'createFile', 'modifyContent', 'createDir', 'move', 'delete'
    generation          TEXT NOT NULL,              -- 本操作产生的不可变代次 ID
    payload_id          TEXT,                       -- 物理 Payload 文件名 (Payloads/<vaultId>/<payload_id>)
    payload_size        INTEGER DEFAULT 0,
    payload_hash        TEXT,                       -- SHA-256 校验和
    source_path         TEXT,                       -- 源远端路径 (移动/重命名)
    target_path         TEXT NOT NULL,              -- 目标远端路径
    expected_base_etag  TEXT,                       -- 期待的基线版本 (用于 If-Match，新建为 NULL)
    dependency_ids      TEXT,                       -- JSON 数组：前置依赖的 operation_id 列表
    phase               TEXT NOT NULL DEFAULT 'prepared', -- 'prepared', 'committed', 'sending', 'succeeded', 'failed', 'blocked', 'cancelled'（候选，D-09 忽略规则取消终态，D.6.1.2 待生产；详见附录 §3.1）
    retry_count         INTEGER NOT NULL DEFAULT 0,
    next_retry_at       REAL,
    last_error_code     TEXT,
    last_error_message  TEXT,
    created_at          REAL NOT NULL,
    updated_at          REAL NOT NULL,
    source_stable_id    TEXT,                       -- 接受期 VFS 稳定身份（v2 新增，旧行保持 NULL）
    create_acceptance_id TEXT,                      -- v5：journal-first create 的接受日志 ID（普通行 NULL）
    FOREIGN KEY (vault_id, object_id) REFERENCES sync_items(vault_id, object_id) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_wal_queue ON sync_operations_wal(vault_id, phase, next_retry_at);
CREATE INDEX IF NOT EXISTS idx_wal_object ON sync_operations_wal(vault_id, object_id);

-- 3. 不可变代次表 (Item Generations)
CREATE TABLE IF NOT EXISTS item_generations (
    generation_id       TEXT PRIMARY KEY,
    vault_id            TEXT NOT NULL,
    object_id           TEXT NOT NULL,
    payload_path        TEXT NOT NULL,              -- 相对或绝对物理路径
    size                INTEGER NOT NULL,
    sha256              TEXT NOT NULL,
    is_dirty            INTEGER NOT NULL DEFAULT 1, -- 1: 尚未被远端完全确认; 0: 已同步清洁
    committed_at        REAL NOT NULL,              -- 本地确认时间
    confirmed_at        REAL,                       -- 远端确认时间
    etag_received       TEXT,                       -- 成功上传后服务端返回的 ETag
    accepted_name       TEXT,                       -- schema v4：该代次接受期明文显示名
    accepted_modified_at REAL,                      -- schema v4：该代次接受期明文修改时间
    FOREIGN KEY (vault_id, object_id) REFERENCES sync_items(vault_id, object_id) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_generations_object ON item_generations(vault_id, object_id, is_dirty);

-- 4. 墓碑记录表 (Tombstones - 保证从旧 Anchor 回放删除与防复活)
CREATE TABLE IF NOT EXISTS sync_tombstones (
    tombstone_id        TEXT PRIMARY KEY,
    vault_id            TEXT NOT NULL,
    object_id           TEXT NOT NULL,
    last_known_name     TEXT NOT NULL,
    remote_path         TEXT NOT NULL,
    base_etag           TEXT,
    deleted_at          REAL NOT NULL,
    remote_confirmed    INTEGER NOT NULL DEFAULT 0, -- 是否已在远端执行成功
    -- （O-07 删除语义简化令：recovery_payload_id/retention_until 字段取消——无恢复副本、无 30 天保留窗口，墓碑=防复活最小元数据）
);

CREATE INDEX IF NOT EXISTS idx_tombstones_vault ON sync_tombstones(vault_id, remote_confirmed); -- O-07：retention_until 字段取消

-- 5. 缓存租约与锁表 (Cache Leases - 保护活跃文件不被 LRU 清理)
CREATE TABLE IF NOT EXISTS cache_leases (
    lease_id            TEXT PRIMARY KEY,
    vault_id            TEXT NOT NULL,
    object_id           TEXT NOT NULL,
    holder_component    TEXT NOT NULL,              -- 'FileProvider', 'ThumbnailGenerator', 'Uploader'
    lease_type          TEXT NOT NULL,              -- 'read', 'write', 'pinned'
    acquired_at         REAL NOT NULL,
    expires_at          REAL NOT NULL,              -- 超时时间 (防止进程崩溃产生永久死锁)
    FOREIGN KEY (vault_id, object_id) REFERENCES sync_items(vault_id, object_id) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_cache_leases_lookup ON cache_leases(vault_id, object_id, expires_at);

-- （AD-46 R-1 实现偏差注记：当前生产实现不使用本表——驱逐保护由 flock 文件租约
-- （CacheService+Access.swift withEvictionLease，leases/<sha256>.lock，LOCK_EX|LOCK_NB）
-- + 进程内 activeAccesses 计数 + isProtected 查询（legacy sync_queue/sync_metadata）承担，
-- 功能等价且 fail-closed；本表保留供未来跨组件租约可视化/查询激活，届时需补写入点与消费方）

-- 6. 增量变更日志表 (Change Log - 专供 FileProvider enumerateChanges 查询)
CREATE TABLE IF NOT EXISTS sync_change_log (
    revision            INTEGER PRIMARY KEY AUTOINCREMENT,
    vault_id            TEXT NOT NULL,
    object_id           TEXT NOT NULL,
    change_type         TEXT NOT NULL,              -- 'added', 'updated', 'deleted'
    changed_at          REAL NOT NULL,
    old_parent_id       TEXT,                       -- schema v3：跨父 move 的事件期旧父；根显式为 'ROOT'
    event_id            TEXT                        -- schema v3：可幂等恢复的事件身份；普通事件为 NULL
);

CREATE INDEX IF NOT EXISTS idx_change_log_rev ON sync_change_log(vault_id, revision);
CREATE UNIQUE INDEX IF NOT EXISTS idx_change_log_event_id
    ON sync_change_log(vault_id, event_id) WHERE event_id IS NOT NULL;
```

> **接受期稳定身份（schema v2，2026-12-11）**：`sync_operations_wal.source_stable_id` 与 legacy `sync_queue.source_stable_id` 必须在新对象登记 VFS 后、首次远端尝试前捕获同一身份；worker 只消费操作自身携带的身份，不得在 claim 后按当前路径键反猜。v1→v2 仅追加 nullable 列并设置 `user_version=2`，既有行保持 NULL，禁止按当前 `object_id` 回填。新对象双轨写入还须在同一提交租约内持久化精确的 `WAL operation_id ↔ legacy item_id` 链接，不能用同路径、同时间或同代次猜测配对。
>
> **创建接受双轨闸门（schema v5，2026-12-11）**：v5 仅追加 nullable `sync_operations_wal.create_acceptance_id` 并设置 `user_version=5`，历史行保持 NULL（NULL = pre-v5 调度行为逐字不变）。journal-first create 在 `prepareCreate` 落库时写入接受日志 ID；只要 `createAcceptance:<id>` 仍存在于持久提交日志，`nextReadyWAL` 必须跳过该行并继续向后扫描（闸门是队列顺序中的「洞」而非队尾），`claimWAL` 亦必须拒绝领取。这样「WAL 已激活但接受日志未退役」的崩溃现场（legacy 镜像仍 `create_acceptance_ready=0`）不会先于双轨激活上传。日志退役后不会再重建，因此单次读取即足以证明双轨完成；有接受 ID 但无法读取 legacy 日志（纯 WAL 组合）时按「未激活」fail-closed 处理，只有无接受 ID 的行才允许纯 WAL 兼容路径。

> **代次接受期元数据（schema v4，2026-12-11）**：`item_generations` 仅追加 nullable `accepted_name/accepted_modified_at` 并设置 `user_version=4`，历史行不回填。上传的显示名、明文大小与修改时间必须属于本操作自己的 generation，不得读取同键更新代次的 `sync_items`。legacy `sync_queue` 对应保存 nullable `accepted_size/accepted_modified_at`；升级前缺少快照的在途上传保持 claimed/sending，不能借当前路径键元数据补造所有权证明。
>
> **枚举事件身份与跨父投影（schema v3，2026-12-11）**：v3 仅追加 nullable `old_parent_id/event_id`，设置 `user_version=3`，历史行不回填。跨父 move 仍写一条 `updated`，并在接受换键前捕获旧父写入 `old_parent_id`；根旧父必须显式编码为 `ROOT`，与“无搬出投影”的 NULL 区分。feed 在同一 anchor 窗口内累计对象的全部旧父，最终仍按 `object_id` 后写折叠：最终父收 `updated`，窗口内其他旧父收仅存在于本批内存投影的 move-out `deleted`，workingSet 不收该投影；不得向原始日志写对象级 `deleted`。A→B→A 时最终父 A 只更新，B 搬出；同父 rename 不产生自删。completion 事件以 receipt 的 `entryId` 为 `event_id`，必须先于 queue/receipt 销账持久化；重放须校验同 vault 下事件归属同一对象且为 `updated`，唯一部分索引保证崩溃重放不新增 revision。
>
> **删除身份 fail-closed 注记（2026-12-11）**：v3 仍未记录事件期 `stable_id`。同键删除重建、多代重建及未写 `added` 的 Direct 创建路径，使消费时按当前 `object_id` 反查外部标识无法证明旧删除属于哪一代对象。因此 `revision > anchor` 的原始扫描窗口一旦出现真实 `deleted`，feed 必须在折叠、容器过滤、部分交付及 anchor 推进之前抛出 `deletionIdentityUnavailable`；Enumerator 将其映射为 `.syncAnchorExpired`，由系统全量重枚举后从当时 MAX revision 恢复。普通 `added/updated` 仍按 `object_id` 折叠。删除生产者必须按每次实际 `clean → deleted` 状态迁移记录事件，禁止用全历史 `object_id` 去重而吞掉同键后续代次；同代重复对账则不得重复写日志。未来若要恢复精确增量删除，必须先在事件中持久化稳定身份并覆盖全部生产者，不得用当前同键映射代替。

### 3.1 phase 枚举值语义表（D-09 忽略规则取消终态增补候选）

> 增补候选登记（REQ001-D.6.1.4，2026-12-08）。D.6.1.2 实现前 'cancelled' 无生产路径，标"候选"；D.6.1.2 合并后改标"已落地"。

| 枚举值 | 生产者 | 消费者 | 终态性 | 语义 |
|---|---|---|---|---|
| `prepared` | DDL DEFAULT | 无运行时消费（Committer 直接写 'committed'） | 非终态 | DDL 默认值，实际未使用 |
| `committed` | SyncGenerationCommitter INSERT | nextReadyWAL/claimWAL/nextRetryDateWAL/retryTransientWAL WHERE | 非终态 | 已落盘待发送 |
| `sending` | claimWAL SET | 幂等非 upload 的 resetAbandonedWAL；upload 仅由 receipt/严格内容证明恢复 | 非终态 | 网络传输中或等待崩溃恢复证明 |
| `succeeded` | recordWALSuccess SET | 无（终态） | **终态** | 远端确认成功 |
| `failed` | recordWALFailure SET（permanent） | 无（终态） | **终态** | 永久失败 |
| `blocked` | recordWALFailure SET（conflict/auth） | 无（终态，等 G-C.3 恢复） | **终态** | 冲突/鉴权失败 |
| `cancelled`（候选） | D.6.1.2 重评估事务 SET（待实现） | 无（终态，WHERE phase='committed' 隐式排除） | **终态** | D-09 忽略规则取消：命中 .vaultignore 规则的已排队 WAL 操作被取消，不再执行。committed→cancelled（仅取消待发送，sending 不中断）；synced 仅停后续（不追溯删除远端）；规则移除后 D.6.3 不恢复 cancelled 行而是重新入队新 WAL 操作。 |

**消费侧不变量**：所有消费函数使用 `WHERE phase='committed'` 精确等值谓词（SyncOperationsWALQueue.swift:111/137/300/353），cancelled 行天然被隐式排除。新增消费函数须维持此不变量（用精确等值谓词或显式 `AND phase != 'cancelled'`）。

**D-09 决策上下文**（design/REQ-001.md:378）：① committed 取消（phase='committed'→'cancelled'）；② sending 不中断（在途上传完成后不再产生新任务）；③ synced 仅停后续（已同步文件不追溯删除远端副本）；④ 补推走 reconciliation（规则移除后下一轮对账发现缺口→正常入队）；⑤ .vaultignore 自身同步（多客户端共享规则，D.6.2）。

**Payload 清理协调（R-3）**：cancelled 行的物理 Payload 清理时机归 D.6.1.2/D.6.1.3 协调（D.6.1.2 标 cancelled + generation is_dirty，D.6.1.3 sync_status 回退后解除引用，payload 清理由 item_generations 引用计数驱动），不由本枚举登记裁决。

---

## 4. 核心事务流程

### 4.1 新建文件与修改提交序列 (Commit Pipeline)

```mermaid
sequenceDiagram
    autonumber
    participant FP as FileProvider Extension
    participant Payloads as Immutable Payload Disk
    participant DB as SQLite WAL (Authoritative)
    participant Worker as Sync Network Worker
    participant Remote as Storage Backend (WebDAV/S3)

    FP->>Payloads: 1. 写入临时文件并执行 fsync
    Payloads-->>FP: 返回不可变 payload_id 与 SHA-256
    
    rect rgb(240, 248, 255)
        Note over FP,DB: 2. 权威数据库事务 (Atomic Transaction)
        FP->>DB: BEGIN IMMEDIATE
        FP->>DB: 插入 item_generations (is_dirty = 1)
        FP->>DB: 插入 sync_operations_wal (phase = 'committed', If-Match / If-None-Match)
        FP->>DB: 更新 sync_items (sync_status = 'localCommitted', current_generation)
        FP->>DB: 记录 sync_change_log (自增 revision)
        FP->>DB: COMMIT
    end

    FP-->>FP: 3. 向 Finder completionHandler 返回本地保存成功
    
    Worker->>DB: 4. 轮询/唤醒：领取就绪 WAL 任务 (CAS 标记 phase = 'sending')
    Worker->>Remote: 5. 发送条件网络请求 (带 If-Match 或 If-None-Match)
    
    alt 条件成功 (200 / 201 / 204)
        Remote-->>Worker: HTTP 201 Created (ETag: "abc")
        Worker->>DB: 事务：WAL 标记 succeeded，更新 sync_items(etag, synced)，标记 generation dirty=0
        Worker->>Payloads: 标记 Payload 可进入常规清洁缓存管理
    else 前置条件不满足 412 Precondition Failed
        Remote-->>Worker: HTTP 412 Precondition Failed
        Worker->>DB: 触发冲突分叉逻辑 (见 4.2 节)
    else 网络超时 / 5xx / 取消 / 上传后本地校验失败
        Worker->>DB: 事务：记录 last_error 与证明重试时间，upload 保持 sending/claimed，保留 Payload
        Note over Worker,DB: 仅请求开始前的校验失败可回到 committed/未领取退避态
    end
```

> **上传在途换键与回执所有权（2026-12-11）**：上传 U 以来源键 S 开始后，若用户 rename/move 已被接受为 S→M，随后旧上传按原名称返回临时键 T，则当前对象必须继续为 M；旧上传只确认自己的 `operationId/generationId`；T 不存在时仅登记内部 `T→M` 解析链，禁止再执行 M→T 或消费 M 的 move successor。remote-only 首次 receipt 协调前若 T 已有独立当前身份，其所有权不可证明，必须保留 receipt 与现场并 fail-closed：不得删除 T、退役/迁移其 Finder 身份或写入 T→M；旧版本已物化的临时 T 也不得仅凭名称、大小或路径猜作本操作所有。若 completion receipt 重放时 S 已由新对象复用，必须以 receipt 捕获的稳定身份直接定位原对象当前的 M/T，并且只按原 `operationId/generationId` 精确重关联；禁止按 S 批量改写新对象的 `sync_items`、其他 WAL、generations、cache leases、metadata 或 legacy queue。升级前无稳定身份的 receipt 若遇到当前 S 身份与历史 S alias 并存，所有权不可证明，必须保留 receipt 和现场并 fail-closed，不得以 T 是否已折叠作为消歧依据。legacy-only 在途 move 未写 WAL successor 时，完成回执仍须保留 M 的位置字段与未决状态，仅向该 move 传递已确认基线 ETag；更新的 WAL/generation 保留内容代次所有权，但不得阻止 M 的 name/parent/path 合入。WAL 成功与 legacy queue 提交之间若发生崩溃，只要 `completion:<operationId>` 仍存在，启动残留清理就必须保留其精确关联的 L_U，供 receipt 重放原子完成后继 ETag handoff 与 receipt 退役。
>
> **remote-only 网络阶段与同键回执**：队列执行的 encrypted upload 在网络阶段只返回远端确认项，不预先写 VFS、cache 或持久 metadata；上传前捕获的稳定身份与持久 completion receipt 是后续本地提交的唯一所有权凭据。禁止用“先查 alias、再物化”分离两步规避换键，因为检查与后续写入之间仍存在 TOCTOU。`T==S` 与 `T!=S` 必须走同一 receipt 身份协调；receipt 协调前不得通过捕获的 S 或返回的 `uploaded.id` 写持久 metadata。若 legacy-only S→M 后 sync_v2 仍留有 S，而用户已在 M 提交更新的 O_2/G_2，则合并 S/M 双镜像时必须保留 M 的 `size/local_modified_at/current_generation`，再合入 M 的位置字段与旧上传的基线 ETag；仅旧 O_U/G_U 可标记完成/清洁，O_2/G_2 继续保持待发送/dirty，crash replay 不得改变此所有权。若 M 已由后继置为 `conflict/pendingDelete/deleted`，合并且仅迁移 S 的精确子引用并保留 M 的完整 `sync_items` 行；旧上传不得覆盖 M 的内容、位置、ETag 或状态，墓碑与后继操作继续归 M 所有。
>
> **失败与 412 的同一所有权边界**：legacy/WAL 的 transient、permanent、auth、lock、conflict 失败都先按精确 `operationId/item.id` 记录原操作；对象级 metadata、Finder 通知与 auto-fork 只能使用接受期稳定身份解析出的当前对象，并受后继操作/generation 守卫约束。身份缺失或 alias 所有权不可证明时，除原操作的精确失败记录外不得触碰任何路径键镜像。队列执行的 remote-only 上传收到 412 时，必须在 cache、metadata、VFS、auto-fork 写入之前直接抛出前置条件失败；普通交互式上传的冲突处理不属于该例外。**412 是明确的前置条件失败，不因远端字节相同而经内容证明改判成功**；自动错误后证明只用于传输/5xx 等结果不明场景。接受期的明文 `size/localModifiedAt` 必须贯穿 VFS 登记、generation/WAL 以及 direct/encrypted 成功收尾，不得用回执构造时的时钟或密文尺寸覆盖。

### 4.2 冲突检测与分叉算法 (Conflict Forking Protocol)

当修改操作收到 `412 Precondition Failed` 或新建收到 `412 / 409 Conflict` 时：

1. **绝对禁止回退为无条件覆盖**：严禁剥离 `If-Match` 重新 PUT。
2. **下载当前远端新版本**：
   - 提取远端当前的 ETag 与内容，存入临时缓存。
   - 解析远端修改者信息与远端修改时间。
3. **保留本地修改并自动分叉**：
   - 原 `object_id` 接受远端新版本，元数据更新为远端 ETag，状态转为 `.synced`。
   - 为本地未同步的内容创建新的分叉文件：
     - 文件名规则：`<原文件名> (与远端冲突的副本 <格式化日期时间>).<扩展名>`。
     - 生成全新的 `object_id_fork`。
     - 写入 `sync_operations_wal` 作为全新的 `createFile` 任务（携带 `If-None-Match: *`）。
4. **通知系统与用户界面**：
   - 向 Finder 触发当前目录的刷新通知，展示并列的两个文件。
   - 在应用 UI 的“同步冲突中心”展示分叉提示，供用户比对或决定是否合并删除其中一个。

> **自动分叉的跨库恢复**：分叉是新逻辑对象，必须先登记 VFS，再把同一 `sourceStableId` 写入 WAL 与 legacy。VFS、sync_v2 与 legacy 是不同持久库，不得把任一步失败吞成“已完成”；重试必须幂等复用已接受的分叉身份。若 WAL 已提交而 legacy 镜像/精确 link 尚未提交，恢复须从该 WAL 行重建镜像并链接其真实 `operation_id`，不得再生成第二分叉，也不得用路径或时间启发式配对。`acceptSavePersistent` 的失败必须向上可见，由持久 enqueue journal 与下一轮重试完成恢复。
>
> **创建分叉的精确谱系（createFile 412）**：create 变体分叉由 `sync_create_lineage` 以**不可变来源键**（origin operation id）唯一标识；同源重试（即使路径改名、派生代次为空、WAL↔legacy link 已消失）必须复用既有分叉，不得硬失败或再分叉。来源稳定身份（`origin_source_stable_id`）是 link 丢失时唯一的恢复回退键，同对象+同稳定身份出现多条谱系即视为歧义并 fail-closed。分叉自身再遇 412 时，必须按 `fork_operation_id` **或** `fork_object_id` 判定并抑制 fork-of-fork，不得依赖 link 存活。谱系表无外键，原对象删除后仍保留（幂等重放依据）。
>
> ⚠️ **未解决范围（不得宣称完整自动分叉覆盖）**：`modifyContent` 412 / 手工“保留两者”的 `performForkBoth` 仍走旧启发式——仅按 `conflictFileName` 前缀 + 父目录 + `.pendingUpload` 去重，经 `acceptSavePersistent` 入队，不具备上述精确谱系/幂等/抑制保证。该路径的精确来源谱系设计尚未立项，任何文档或报告不得把它计入 create 分叉的精确覆盖范围。

### 4.3 未启动上传的重命名接受（Unstarted Pending Upload Relocation）

已接受但**尚未领取**（legacy `started_at IS NULL` 且 WAL `phase='committed'`，无 completion receipt）的上传，其 legacy 行、WAL 操作与代次是**同一个接受**。用户重命名 S→M 时只改一条轨道会造成另一条轨道上传旧键或留下陈旧 committed 行，因此必须在同一消费租约（`consumer.lock`）→ 提交租约（`commit.lock`，先重放本地 journal）序列内分类：

1. **精确对判定**：恰好一条 legacy 上传行、一条 upload 型 WAL 行、一个代次，三者由 durable `sync_wal_legacy_links` 精确互链，稳定身份/目标路径/接受快照（size/SHA-256/mtime/expected ETag）一致；无 completion receipt、无待激活 create acceptance、目标键无独立归属。跨父移动必须使用**实际接受的新父**，不得回落 ROOT。
2. **未启动→原位重接受**：不创建 move 后继、不产生第二次 PUT。以 `operationId/generationId/legacy item id/sourceStableId` 不变为前提，将 WAL `object_id/parent_id/target_path`、代次 `object_id/accepted_name`、`sync_items` 展示（`localCommitted/current_generation`）、`sync_operations_wal` 目标以及 legacy 操作名/父/直连路径统一改写到 M；接受期明文 size/mtime/hash 与条件基线不变。此后两个调度器只会对 M 发起一次条件 PUT。
3. **持久重定位意图**：跨数据库写入前先写入 `sync_commit_journal` 的 `relocation:<id>` 意图（含精确 O/L/G 身份、旧/新身份/路径/名/父、payload 与接受快照）。冷重放按精确 ID 幂等前滚，容忍任意已完成前缀，绝不新建 VFS/对象/代次/WAL/legacy/move/change 事件；仅当 VFS、metadata、legacy 与 sync_v2 全部位于 M 后才移除意图。展示事件使用确定性 `event_id = relocation:<id>`。
4. **领取竞争与混合状态**：身份/所有权不可证明、目标键已有独立归属、两轨不一致或租约忙时，必须在改动 VFS 或任一轨道**之前**返回可重试的重命名错误。单轨 legacy 调度下的正常 in-flight 形态是 legacy claimed + WAL `committed`（双轨调度可为 `sending`）：两者均保留 S + 依赖 move 后继，M 在 MOVE 完成前保持 pending；仅无证明的 WAL `sending` + legacy 未领取等不一致组合 fail-closed。
5. **旧上传先完成的精确反向链接**：legacy 上传执行前按 durable 反向链接定位同一 accept 的 WAL 操作；若确认等价，completion receipt 必须携带 `SyncWALCompletion(O)` 与 `legacyItemId=L`，随后 `recordWALSuccess(O)` 并完成 L，避免遗留陈旧 committed S 行；仅此精确反向链接允许 `wal.operationId != item.id`。残留清理必须同时保护 `completion:O` 与 `completion:L`。
6. **完成回执路径护栏**：reconciliation 之前保留 `receipt.remotePath`；回执只可在“确认路径等于对象当前目标”或“存在独立确认的后继 MOVE”时把当前对象标记为 `synced`。`successorStatus == nil` 不是目标证明——不满足时必须在写 metadata/`recordWALSuccess`/`completeItem` 之前停止，保留 receipt 与原 claim，且绝不盲目重试 PUT。

---

## 5. 崩溃恢复与启动对账规范 (Crash Recovery)

当应用启动或 File Provider 扩展进程被系统重启时，必须按以下顺序执行启动自愈：

1. **WAL 悬空任务对账**：
   - 查询 `phase = 'sending'` 的所有任务。由于进程意外退出，网络请求可能已经发送到服务端，也可能尚未发出。恢复顺序固定为：持久 `completion:<operationId>` receipt → 同进程 volatile receipt（最终化前先补写持久 receipt）→ 严格远端内容证明。
   - Direct upload 必须取得强 ETag，以 `If-Match` 钉住同一远端 revision 下载并比较全部字节；Encrypted upload 必须下载钉版密文、独立解密并比较接受期明文全部字节。尺寸、弱 ETag、路径或名称相同均不是成功证明。
   - 只有严格证明命中才经正常 completion receipt 身份协调补交成功事务，不再次 PUT。证明缺失、失败、内容不符、后端不支持或接受期快照/Hash 不可用时，WAL upload 保持 `sending`，legacy upload 保持 `started_at` claimed，等待后续证明恢复；禁止重置为 `committed`/未领取状态，禁止盲目第二次 PUT。幂等非 upload 操作可按各自规则 reset。
   - **内容证明后的本地异常不是重发许可**：receipt 持久化、VFS/metadata 协调、WAL 成功事务或 legacy queue 提交任一失败，都必须保留 `sending` 与已持久 receipt/现场，交由下一恢复轮次重放。
2. **孤儿 Payload 清理**：
   - 扫描 `Payloads/` 目录下的所有文件，与 `item_generations` 和 `sync_operations_wal` 对账。
   - 任何不在数据库中、且修改时间超过 2 小时的无主临时文件才允许安全物理删除。
3. **数据库损坏防护**：
   - 启动时执行 `PRAGMA integrity_check(100)`。
   - 发生数据库损坏时，**禁止静默删除重建**。必须将损坏的 `sync_v2.db` 重命名归档为 `sync_v2_corrupted_<timestamp>.db`，并保留所有已有 Payloads，提示用户导出未同步修改后再初始化。
