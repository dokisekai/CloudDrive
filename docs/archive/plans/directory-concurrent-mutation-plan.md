# 目录复制、移动与持续编辑的并发一致性方案

状态：设计与验收计划，尚未实现。当前 build 25 只修复已定位的旧列表正向回写和断网遗留目录状态；不把后续方案混进本次安装。

## 1. 核心边界

- macOS File Provider 管理按需下载、系统物化、Finder 的本地操作交付以及本地文件协调；不能将它当成整个目录树的分布式锁。Finder 的递归复制可能给出独立创建目录/创建文件回调，不保证暴露总批次开始、结束或原始源目录。
- CloudDrive 通过协议抽象层作条件写与事务保护。严格保持 Cryptomator Format 8：移动目录只迁移目录指针，ID 与后代密文地址不变；复制目录使用新 ID；普通复制传输独立文件内容，不引入私有云端索引、共享指针或虚构秒传。
- 不锁整个库、不要求用户停下编辑，不改变废纸篓机制。并发保护集中于有冲突的写操作，普通读取和独立子树正常并行。
- 任何可能已远端执行但返回失败的请求，只能先核验结果；不能盲重放、取消已提交的写入或提前删除其唯一有效 payload。

## 2. 操作身份与依赖模型

每次操作绑定 vault ID、新旧稳定对象 ID、父目录 ID 与目标名、内容 generation、强版本、唯一 operation ID，保留不可变 payload（有内容的操作）。同名重建必须分配新稳定 ID。目录 ID 用于追踪移动前后同一目录，路径不是身份。

在相同 vault 的相交命名空间中保护短期事务，考虑源目录、目标父目录/目标名称和祖先链。先建立可持久恢复的依赖，再开始网络写入，确认收到可靠回执后才推进下游。不要跨所有目录或所有 vault 持全局长锁。对没有批次信息的 Finder 创建回调，不得因猜测复制仍在进行而永久阻塞其他任务。

## 3. 具体操作规则

| 场景 | 行为 |
|---|---|
| 移动目录时新增或编辑后代 | 以稳定父 ID 接受并保存新内容；等待有依赖的命名空间事务确认，再基于实际最新父链提交；独立子树操作不挡。加密目录 ID 不变，无需迁移整棵密文。 |
| 移动目录时再改名/移动/删除祖先或子目录 | 建立明确顺序；冲突动作排队或向系统报告可重试，绝不能用旧路径覆盖或删除新身份。 |
| 复制目录时修改源文件 | 单文件按已接受的源快照或 Finder 已交付的不可变内容生成副本；不宣称系统批量复制具备整个子树的原子快照。若确有版本冲突且还未受理，重新读取或明确失败。 |
| 复制目标目录未建好就新增/编辑/删除 | 在独立目标 ID 上排队，依赖父目录创建；源目录与目标目录独立。 |
| 同名文件新增→删除→再新增／反复循环 | 每次创建新身份。未发送的新增可与随后删除合并；已经发送、确认或不明状态必须先核验原代次，再按原身份条件删除。新代次不能被旧回执或旧删除覆盖。 |
| 上传中修改、删除、重建 | 新修改另存 generation，不改已经发送的快照；旧回执仅确认对应代次。新身份与旧身份保持严格隔离。 |
| 取消、断网、进程退出 | 保留待处理 payload 和原生版本证据；释放进程本地锁。若远端提交结果不明，保留持久事务状态，先只读核验再恢复，不自动移除记录。 |
| 外部客户端同时修改 | 不假定遵守本地锁；始终保留强版本和目标不存在等远端条件，真实冲突不覆盖。必要时按既有冲突副本机制处理。 |

### 示例：文件 x 的 A→删除→B→删除→C

A、B、C 是各自独立的稳定 ID，不是同一个文件名的 in-place 更新。若 A 和 B 从未发送，可取消其创建链；C 是新建任务。若 A 正在发送，先等 A 的回执或复核，DELETE 只允许作用于 A 的已确认版本；之后才轮到 B/C 所指的独立文件。失败重试携带原操作 ID、稳定 ID 及版本，不重用路径上的新文件。若 A 已不明提交且 B/C 正在本地出现，保存 B/C，不重发 A，更不盲删当前远端文件。

## 4. 逐阶段实施顺序

1. 先验收 build 25 的旧问题与新批量改名（未完成不得称全通过）。
2. 盘点现有 durable queue、WAL、create acceptance、identity aliases、tombstones、source pointer lease 及 operation gate。优先复用，不另造重复队列。
3. 设计局部命名空间依赖、父目录受理依赖、目标名称保留与同名代次隔离。定义冲突、等待、确认、未知和取消状态；文件内容上传与目录命名空间保护分离。
4. 逐入口接入创建、改名、移动、复制、删除、上传确认和恢复；任何真实网络写仍需条件版本保护。先实现可证实的最小安全行为，不宣称不受支持的批次原子性。
5. 逐协议隔离实机验收，故障注入后对照系统状态和物理远端；性能记录真实远端确认耗时与操作数。

## 5. 验收矩阵

每协议独立合成测试 vault，采用可控延迟/中断服务；WebDAV、S3、SMB、FTP、NFS，FTPS 暂缓。表中每项分别验证单文件、单目录、多文件、多非空目录、混合多选（目录含至少三层，额外深路径用边界用例）。

- 移动/复制中：向源/目标新增文件和子目录、改名、编辑、再次移动、删除；不相交目录持续写入。
- 同名 create/delete/create/delete/create，覆盖请求未发、远端刚确认、响应丢失及重试四种时间点；最终 C 内容必须唯一正确，A/B 的旧回执不可删除 C。
- 打开文件编辑、边上传边保存新代次，检查原快照和最新修改不串。
- 方向相反的重叠移动、同级重名、循环目录、跨 vault 同名与别的独立操作。
- 失败：断网、恢复、取消、进程崩溃重启、重试超时，确保不会产生永久锁、假成功、错误覆盖或重复密文。
- 证据：Finder 每个顶层目录/文件的稳定 ID、isUploaded/错误，原/目标真实目录指针与物理密文哈希，WAL 持久确认、旧身份永久退役，新代次正确。下载前零物理块；远端状态与界面一致。

验收标准：无数据损坏/串库/误删/重复路径；旧版未知回执不能被强行清理；成功和可恢复拒绝都准确报告。失败时保留现场并修复。不得因为性能优化降低版本保护。

## 6. 用户追加重点：移动/复制后连续写入、删除、重建的时间线
验收对象同时包括移动后的稳定目录 ID、复制后的独立目录 ID、同一目录中多个交错文件。序列按持久化接受顺序/数据库单调 revision 和依赖证明，不用系统墙钟或文件名排序。每个操作绑定稳定 ID、独立 generation、目标父链与名称槽；同名 A 删除后 B、C 是不同身份。只可折叠未发送且证实无远端副作用的 create/delete；sending、响应丢失、已确认未收尾时保留旧操作与 payload，先核验/确认其真正远端状态，再允许同名槽后继。旧删除只能条件删除原身份对应的远端版本，不得删除 B/C；旧回执也只能确认其本身，不能替新代次写状态。独立文件 D/E 的工作不应被无关失败阻塞。目录操作完成时重验父链，子树行为保持 Cryptomator ID 规则。若客户端不能安全接受某项，明确可重试，不吞掉已持久受理的用户数据。

实际测试至少包括五种操作序列：A→删除→B→删除→C；A→删除→B→删除（最终不存在）；A→改写→删除→同名B→改名；复制/移动提交期间两个文件反复交错；断线后同名重建、待确认旧回执及独立文件并行。每组分别覆盖未发、在途、远端已提交/响应丢失，观察每一阶段队列与最终远端哈希/名称/身份及 Finder 状态。

## 6. Accepted operation timeline (phase 3 implementation boundary, 2026-12-23)

The queue hardening phase introduces two distinct layers rather than treating a path or a wall-clock timestamp as object ownership:

1. Legacy completion/cancellation only transfers a verified revision along the exact dependency edge to the same nonempty stable ID and vault. A different stable ID retains its own baseline; a missing identity never compares equal. Cleanup triggers now maintain dependency edges only. An old completion whose row is gone does not infer a successor by the reused file path. Modern deletion retains its existing acceptance-time baseline; a retired deletion's identity must not be treated as a live source simply to enable revision handoff.
2. WAL readiness and CAS claim protect existing earlier operations by same stable identity, same exact physical target/source slot, and intersecting ancestor/descendant identities. Independent siblings remain available. The immutable accepted WAL parent survives a missing `sync_items` FK mirror (explicit `ROOT` is different from historical NULL); legacy exact mirror or a format-derived root target is required to recover a historical missing encrypted parent. A local parent row is **not** proof that its remote directory pointer exists. Local rowid ordering covers only retained rows, and is not a durable timeline.
3. Schema v7 adds a single per-vault sync_v2 authority for **new WAL operations**, `sync_namespace_acceptances` with monotonic AUTOINCREMENT sequence, accepted object/stable identity and source/target slot, slot generation, phase, attempted marker and exact legacy-item binding; `sync_namespace_acceptance_dependencies` preserves explicit predecessor sequence IDs. WAL insertion allocates authority in the same SQLite transaction. WAL phase transitions update the retained authority entry; an attempted cancellation stays unknown, whereas a never-attempted prepared/committed cancellation may release the dependency. The exact legacy WAL↔legacy mirror link is durably present before selection; binding to the authority row is replayable via that exact link at legacy preclaim, never inferred from timestamps or path. Both consumers consult the same dependency state, and legacy marks the authoritative attempt before network execution. An unresolved archived row still blocks its own slot, not an unrelated sibling. Old rows are **not backfilled** from path or timestamps; their existing checks remain in place. Legacy-only operations that never had a WAL twin have no such authority sequence yet and must not be reported as covered by this phase. A future release migration must also ensure rollback does not run older consumers against newly accepted timeline rows without respecting the gate.

### Next narrowly scoped change: unify all mutation admissions and slot owners

The current VFS and metadata persistence use a physical name-derived internal `object_id` (direct path or encrypted filename). `sync_items` uses `(vault_id, object_id)` PK, generation/WAL rows reference it, and deletion tombstones are keyed by object/path. Consequently, admitting A DELETE then a same-name B/C CREATE while A still owns a live or unknown receipt cannot be safely implemented by changing a status enum or making existing collision checks permissive. That would overwrite the very ownership evidence needed to reconcile A. The safe change is:

- Allocate accepted operation sequence under the same vault commit lease for *all* admissions, including legacy-only. For creation use existing immutable create acceptance ID/generation/opID/source payload; for move use existing relocation journal IDs. For deletion introduce immutable `DeleteAcceptance` journal carrying exact stable object/slot generation, physical target, known base revision, parent identity and predecessor sequences before allowing a local namespace change. Sequence reservation that has not reached a durable intent/queue is not authorization to execute or a blocker; recover by exact journal and mirror identity.
- Maintain one current slot owner mapping `(vault, parentStableID (or ROOT), normalized-name/physical-target digest) → stableID, slotGeneration`. Allocate a new stable owner/generation only once the previous logical owner has a durable deletion intent, never solely because a remote path is missing or user pressed retry. Separate old owner's operation/generation/payload and deletion receipt from live slot metadata; use a durable retired-owner identity record or shadow storage keyed by stable ID, not a re-used path. Acceptance must be atomic with local VFS retirement/new owner creation or journal-first recovery must reconstruct intermediate steps by exact tokens. New C must not be made the owner of old A WAL/generation FK rows. Migration of sync_items/WAL/generations/tombstones from slot-key ownership to stable ownership requires explicit schema design and compatibility/rollback tests; **do not mass-rekey old or unknown rows**.
- A first upload in `accepted` but never submitted may be superseded by an accepted delete only if no remote attempt and no unresolved receipt exist. Cancel only its own op/generation and release its independently owned payload after no remaining refs. Sending/unknown A remains a predecessor. First prove its exact accepted bytes/strong target revision or verified absence; persist a confirmation receipt for A and then perform A's version-pinned delete. A committed delete against an old stable owner may use only that owner's proof, never a fresh HEAD of the current slot as an invented baseline. If ownership cannot be proven, retain the operation, payload and dependency; user conflict resolution is explicit rather than dropping the unknown predecessor.
- Accept B and then C as distinct local generations when A is logically absent from the user's view, even while A remote cleanup waits. B/C's immutable bytes and slot generation remain separately durable. Dependency edges enforce A upload→A delete→B create→B delete→C create, with cancellation of never-submitted B allowed only with evidence. Other slot D remains eligible. No FIFO assumption based on `created_at`; acceptance sequence is the order. Successful transport receipt and committed local completion have separately observable statuses. Phase/revisions cannot be advanced by stale completion for a different stable ID.
- Directory parent admission remains an independent dependency: child's accepted stable parent must refer to a confirmed remote pointer/content directory, or to a pending directory-creation operation that is itself retained. No implicit recreation of a deleted parent. Ancestor moves retain the stable directory ID and all relevant slot dependencies; independent subtrees still proceed. The existing scoped namespace leases serialize actual conflicting writers, not the entire vault, and pre-claim CAS re-verifies the accepted operation after lease acquisition.

### Required acceptance tests before claiming continuous Finder A/B/C support

- Accept repeatedly same local name A→delete→B→delete→C while first PUT is unsubmitted, sending with deterministic latency, confirmed but local receipt not applied, or outcome unknown. Explicitly assert Finder create/delete callback identities and operation/generation/slot mapping on each accepted step; `A` and `B` cannot rewrite or delete `C`; independent D can finish. For the unknown case assert durable predecessor and no remote write of C until exact verification. Test crash at each acceptance journal/WAL/mirror/slot-owner boundary with a reopened process, not only in-memory state.
- Concurrent directory copy/move plus nested file write/delete/recreate. Confirm stable directory pointer before child write; both source/destination contents checked, no orphaned hashed directory. Multiple independent files/subtrees must not be globally serialized. Force stale selected-operation relocation while admission waits; compare exact source/target/identity/generation at CAS and do not consume retry on mismatch.
- Five test vaults only, only after isolated unit and durable crash regressions pass. Do not claim continuous A/B/C support from a fail-closed collision/refusal, rowid ordering, or newly added authority table alone.

### 7. Regular-file slot contract (implementation coordination, not yet enabled)

- `objectId` is a local VFS owner key and never a transport path. If a name-derived key is occupied by a hidden old owner, the new encrypted owner uses a persistent `file_pending_<UUID>` key; direct-mapping key shape is subject to existing API audit. `stableId` is an independently allocated persistent File Provider identity. `canonicalRemotePath` is explicitly stored and validated by the vault format, independent of the local key. Every later content generation, relocation and deletion addresses its original local owner and stable identity. No old receipt may rekey any hidden owner to the current path-derived key. Directory same-name recreation is not enabled by this work.
- VFS slot projection records parent ID, name, canonical remote path (unique slot), current visible owner key, and exact hidden-owner records (old local objectId/stableId/acceptance token/canonical path). `SyncVaultAccess.hideAcceptedFileDeletion(objectId:stableId:acceptanceToken:canonicalRemotePath:)` is atomic, idempotent only for that exact token and fails if the live owner is different. It removes owner from enumeration, not from stable resolution/metadata/recovery. `isHiddenFileDeletion(objectId:stableId:)` verifies exact owner. `isManagedFileSlot(remotePath:)` lets background remote inventory skip ordinary path-key upsert for a slot awaiting ordered local work. VFS create reservation allocates persistent key under exact slot transaction and create acceptance publishes it; retry reloads reservation, never creates another owner by name alone. No synthetic parent or remote write occurs from this projection.
- Durable `SyncFileDeleteAcceptance` intent: acceptance ID, vault ID, old local objectId, old stable ID, parent ID, name, canonical target path, known base strong revision (optional), exact predecessor upload operation ID (optional, verified through legacy↔WAL linkage), delete operation ID, deletion generation ID, exact legacy delete item ID. Under the shared commit journal lease, persist intent and exact legacy/WAL execution gates before changing either database. Rollforward allocates prepared WAL and matching acceptance/dependency row, marks exact metadata/owner pending delete, creates and links gated legacy delete, hides exact VFS owner, activates prepared WAL, then removes gates+journal atomically. `SyncManager.acceptQueuedFileDeletion(...)` returns only after durable commit. Reopen rolls the same IDs forward, not new allocations. Missing owner/source evidence leaves a diagnostic and gates. History without a trustworthy predecessor or exact legacy↔WAL linkage remains safely rejected.
- `sync_namespace_file_deletions` retains immutable accepted delete evidence after clearing transient journal, keyed by exact delete operation ID + unique legacy ID. `sync_namespace_acceptances.confirmed_etag` records exact positive upload receipt with accepted op/generation/stable/slot identity. Execution resolves accepted delete by its exact ID: use captured strong baseline for confirmed originals, or exact preceding upload's durable confirmed revision; never HEAD a new slot occupant to invent a baseline. If never-sent cancellation was independently proven, an absent target may close a no-op delete, but occupied target retains uncertainty. Only successful or proved harmless cancelled predecessor opens dependent operation. Unknown, stale, weak, changed or missing revisions retain ownership evidence and do not DELETE. Ordinary cross-client conditional mutations remain authoritative, not the local queue.
- Existing legacy-first worker remains the production consumer. WAL and legacy rows share one acceptance sequence and identity; gate applies to both. Pending owner key is not canonical, and all receipt updates and local deletes preserve exact owner. Hidden old owner reconciliation updates only that owner; remote listing overlay suppresses old physical occupants while B/C are locally visible. The final delete retires only its own object key after verified remote completion. User's separate D remains unblocked. False success from local status, missing row or clock ordering is forbidden.
- Upgrade: additive schema and per-vault DB migration; do not backfill unknown historical entries from path; preserve all old data. Crash tests for prepare, WAL, legacy link, hidden owner, activation, completion receipt and gate removal. Legacy older clients must not consume newly accepted records without these semantics. Until every actual Finder→legacy consumer path supports this, existing refusal remains enabled and no claim of continuous support is made.

#### Managed ordinary-file MOVE successor (experimental; disabled outside isolated tests)

The same owner key stays stable across local rename/move. `SyncFileMoveAcceptance` records immutable old parent/name/source physical path, new parent/name/target physical path/new canonical key, stable owner and original local object key, exact preceding upload/MOVE operation, optional strong source base, fixed journal/WAL/generation/legacy IDs. The `sync_namespace_file_moves` durable record outlives the cross-store intent. Prepared operation under both scheduler gates, same-key VFS projection and legacy mirror are replayable; existing upload's accepted physical path, payload, name, and parent are **not rewritten**. A source prior-slot entry is retained by VFS only for validating older receipt ownership; the exact generation/sequence/conditional revision authority remains in the sync journal.

Use the proven preceding operation's destination strong revision as MOVE source baseline. Read-only source revision/target absence preflight precedes backend `moveWithRevision` (which must conditionally move and prohibit overwrite). Persist its verified returned destination revision as MOVE's own receipt, not a fresh HEAD of the current target. Unknown response with old source absent or any occupied destination is not replay authority; retain operation for proof. A repeated attempt with exact unchanged source and authoritative absent destination can reissue the conditional MOVE. Old upload receipt commits only its original accepted target and owner, never rewinds the latest local projection. Later compatible modify/delete receives only the exact predecessor's verified destination revision. WAL handoff is restricted to explicit same-owner dependency and matching source slot; distinct owner CREATE stays conditional create-if-absent. Shortened-name `.c9s` container/sidecar MOVE and directory subtree sequences are separate required work and remain excluded.

Production feature remains OFF. Tests opt in via `CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=1` exclusively in the isolated `CloudDriveTestsRunner` process. Existing persisted intent recovery is independent of this admission toggle. Do not install or enable without end-to-end legacy-first Finder path, crash/fault, direct source/target ownership, same-file multiple pending mutations, independent sibling, and full protocol regression. A single exact ordered successor may permit recovery of an original absent first-create (immutable accepted hash + stable owner + exact dependency + current hidden/moved presentation and conditional create-if-absent); multiple unresolved content generations are not inferred from the latest path/metadata and remain conservative.

### 8. Exact clean and never-dispatched fixture evidence

The reusable `scripts/test-concurrent-fixture-matrix.py` now requires
`--vault-db-directory` in addition to isolated physical fixture evidence.
It opens only the explicit CD-Live vault DBs in SQLite read-only mode and first
verifies the vault_info base path matches the requested test protocol. A
confirmed Finder decoration alone is not a clean baseline: each observed stable
identity must resolve to its exact VFS owner, both legacy and unresolved WAL
must be empty, and two successive observations must agree. Any missing,
inaccessible or changing evidence is not a pass.

For each single-file, multiple-file, single-directory, multiple-directory and
mixed shape, new pre-dispatch cases create the isolated object set and then
delete, modify, or rename before waiting for remote synchronization. To claim
this timing window, legacy and WAL links must match the stable identity and
exact authority row, all retries must be zero, legacy started_at must remain
NULL, and authority attempted must be zero. A controlled remote hold by itself
does not prove that a worker has not dispatched. Without actual positive
evidence, the result is uncovered, not passed. After releasing any fixture
hold, final verification checks confirmed nonexcluded Finder state, identity
preservation or retirement, cold downloaded hash and exact size, physical
ciphertext counts, directory pointer ID/count, and both live and former-owner
queue evidence. Copy/move mixed shapes retain their independent prior cases.
No default ignore rules or production permissions were changed.

The read-only evidence logic is independently tested using disposable
synthetic SQLite databases by `scripts/test-concurrent-matrix-evidence.py`.
No CD-Live write_matrix run has been executed during preparation.

#### Additional durable state and directory plan boundary

- Schema v10 records MOVE-out source slots as predecessors of later accepted target slots, not only prior target paths. A move from A to X releases A's old slot only after exact MOVE confirmation. A second move-out and an archived unresolved MOVE retain the source-slot dependency across reopen. Never infer absence from a retired active WAL row.
- Linked legacy and WAL uploads may own separate immutable staging paths. Both accepted payloads must match the same exact committed generation SHA-256 and size before network send/content proof. Later unsent `modifyContent`, MOVE, and DELETE form an exact same-stable chain with explicit preceding sequence edges; validate all linked active rows and each immutable payload, preserve final accepted metadata/generation, then allow an original absent first-create to use `create-if-absent` with its original bytes. A newly accepted independent file never inherits that revision. Unknown/attempted successors or missing ledger evidence stay blocked. The latest unresolved same-owner acceptance sequence controls the user-visible pending upload/move/delete state, not wall-clock order or an older receipt.
- A known successful MOVE response with no strong destination validator records `committed_source_etag` in schema v11 for that exact immutable MOVE. Reopen never re-issues MOVE. Only a driver explicitly proving path-independent SHA-256 content validators and exact source absence + target content-digest revision equality can finish the revision proof; opaque HTTP/S3 ETag string equality alone does not authorize it. Missing marker after a lost response retains uncertain operation and permits reissue only after exact unchanged original source + absent destination proof. Known success without a proven destination revision stays pending (read-only checks at bounded cadence), not a fabricated success. A real TCP WebDAV fixture separately distinguishes 2xx-no-ETag (nil returned) and post-commit connection loss (exception, one request).
- Schema v12 adds per-operation immutable shortened-file DELETE proof (content revision/size/path, exact prior name sidecar bytes+revision, wrapper and deterministic external stage). Before first content DELETE persist `prepared`→`contentAttempted`, after conditional success or exact original contents absence persist `contentConfirmed`; before first sidecar cleanup persist `cleanupAttempted`, on success and exact absent contents/wrapper/stage persist `finished`. A resumed `contentAttempted` never blindly repeats DELETE of existing content, even if the tag resembles the old one. Reopened `cleanupAttempted` does not re-delete a still-existing name sidecar; safe verified-empty wrapper/stage cleanup may resume. Historical records lack acceptance proof and are not expanded by observing a fresh tag. Tombstone and exact deletion proof check all three physical locations; content disappearance alone is not complete. Experimental owner-chain shortened-file admission remains disabled until full proof integration.
- Directory/mixed deletion next phase needs a **durable acceptance-time subtree plan**, not mutable descendants enumerated on every retry. Capture root stable identity, every known child stable identity + parent ID + name + canonical encrypted pointer/content or shortened wrapper paths + original strong revision/accepted operation lineage. Snapshot completeness is explicit; offline cached/incomplete enumeration is not permission to delete later-discovered remote objects. Persist plan under root operation/generation with per-child immutable identities and content/sidecar/directory-pointer confirmation phases; dependency order ensures child files and empty content directories close before parent pointer. Retain original root and child generations even if local paths are subsequently moved/recreated. No broad recursive remote delete or side-effectful discovery. A newer local/remote child not in the original accepted snapshot blocks physical root cleanup, while independent branches remain available. Mixed selection deduplicates a child only when the same stable identity belongs to the explicitly accepted parent snapshot, never by path alone. Continue only each recorded child's authorized proof; root receipt is issued after the full accepted snapshot is complete and no new/unclassified member is detected. Directory subtree acceptance and shortened child proof still require implementation/isolated crash and real-protocol tests.

#### v13–14 settled subtree and shortened MOVE implementation boundaries

The settled directory path now admits only an exact local subtree under an
exclusive namespace lease and validates the independently complete physical
Cryptomator tree before the first durable mutation intent. Capture every member's
immutable stable ID, presentation, accepted revision and physical proof. The
root operation journal, immutable per-member JSON, all per-action predecessor-
ordered stages, child tombstones and exact legacy/WAL twin are persisted before
the local hide is published. Existing unknown or dirty descendants, unlisted
external members and missing credentials block admission without remote writes.
Physical collection listings must be unfiltered; native transaction-stage
absence is accepted only with proof that the accepted driver never creates that
stage. The worker validates the complete action set before any network mutation,
processes descendants deepest first, conditionally unlinks exact members, and
only invokes a protocol's nonrecursive verified-empty collection removal.
External additions stop removal before deleting directory ID backup or pointer
metadata. Uncertain member/collection actions are confirmed only by exact
absence; existing uncertain targets are retained. Cold recovery never captures
new member revisions. The old hidden tree retires only after durable completion
of every recorded member. Same-name directory creation is rejected until the
old root receipt; no unresolved UUID reuse is permitted.

The v14 shortened MOVE journal is distinct from simple ordinary MOVE. A retained
operation-scoped encrypted payload (size, SHA-256, inode/device, mtime/ctime)
and captured source/target Format 8 layout are recorded before remote actions.
Durable phases cover exact operation marker reservation, optional target wrapper,
optional target name sidecar, target ciphertext publication, original conditional
source deletion, source wrapper cleanup, and marker release. An uncertain
target publication is only restarted when its physical target is proven absent
and conditional creation can protect a concurrent writer. Existing targets are
never adopted by equal bytes alone. A returned strong target content revision
plus independently verified cipher hash is persisted before original source
deletion. Unknown source deletion never repeats against a present path. Source
and target proof is rechecked for cleanup. The retained ciphertext is released
only after exact WAL + legacy completion; interrupted cleanup safely leaves
an operation-owned retained file rather than risking the only recoverable bytes.
This is not cross-client global rename atomicity. Feature admission remains
disabled pending production-path and six-protocol validation.

The legacy receipt's MOVE successor lookup now requires the exact predecessor
edge, same vault, and identical nonempty stable owner, not merely a matching
physical source path. A distinct stable owner may reuse that path without
inheriting the old receipt or its presentation state.

Still required: durable pending-child directory admission with explicit receipt
frontiers, old hidden slot/new UUID dependencies, typed directory-create physical
receipts, directory pointer MOVE (not file payload MOVE), mixed-selection fault
and real Finder/protocol validation. The settled snapshot deliberately does not
treat dirty or partially materialized directories as equivalent.

#### Pending-child graph and independent directory creation (v15–16)

The experimental directory creation API allocates a fresh directory UUID,
stable Finder identity, operation ID, generation ID, and legacy queue ID at
acceptance. Its journal rolls the VFS directory token, sync_v2 authority, metadata,
and exact legacy mirror forward without inferring identity from the path. A
same-path replacement may bind only to the exact old-root delete plan token;
all older unresolved slot operations must be part of that delete's explicit
dependency ancestry. New children use the new root's directory ID, never the
old hashed content address. Both schedulers wait for the recorded predecessor
before the new root publishes any pointer.

Pending directory deletion records exact latest accepted generations for
ordinary create/modify files and typed mkdir members, not a list of current
HEADs. At admission, settled members have frozen physical proofs; deferred
members grant no physical action and allow only the accepted canonical
namespace shape (unrecognized members are rejected). The root depends on every
deferred exact operation. The operation-scoped predecessor permit allows
those earlier uploads/mkdirs, and only their recorded ancestor chain, to
finish while the root is locally hidden. It is not a blanket pending-delete
bypass. Once each predecessor is confirmed, resolve its durable strong file
revision or typed physical mkdir receipt, assemble the complete proof, compare
every settled frozen proof verbatim, and persist all remaining actions before
the first delete. Missing/ambiguous receipts, unexpected physical entries,
and unknown owner/path deltas retain the root intent. Pending moves into/out
of the subtree are not yet included because their previous physical slots
require additional immutable deltas.

Schema v16 adds a durable typed mkdir phase state before any network mutation.
The new feature path does not call generic idempotent mkdir for user wrappers.
Reserve the independent content collection exclusively, publish encrypted
original UUID backup by conditional create, reserve the target wrapper
exclusively, publish the optional exact name sidecar conditionally, then
conditionally publish the original UUID pointer. Each returned strong member
revision is persisted before the next phase. An existing unknown collection
or sidecar after a lost response is retained, never adopted. A proven absent
target permits conditional retry. Only the specifically dispatched pointer
phase may recover by exact authenticated original UUID and matching recorded
backup/name revisions. Final typed proof is retained before legacy/WAL
completion. Qualified exclusive collection creation is required; no claim
of global atomicity against an unrelated client that can delete/recreate an
acknowledged empty collection on servers without stable collection revisions.

#### Directory pointer relocation, pending MOVE deltas and hidden targets (v18–19)

Directory MOVE is a dedicated pointer transaction, never a recursive
copy/rename of the hashed content tree. Its accepted root UUID, Finder stable
ID, original and destination wrapper paths, immutable descendant identities,
operation/generation and exact prior target slot token are committed before
projecting the local name/parent. Prior accepted child writes/mkdirs finish
under operation-specific namespace permits for the same unchanged UUID;
subsequent children wait on the earlier MOVE. Exact source mkdir/MOVE
predecessor receipts provide the source pointer/backup/name revisions; a
settled source uses strict authenticated physical proof at admission. A
same-owner move back to an old active source slot, or a new independent mkdir
at that slot, is gated on the earlier exact source-out authority rather than
local name vacancy.

The worker stores an operation-owned external plan marker, exclusively creates
the new wrapper, conditionally publishes exact encrypted sidecar and original
bounded pointer bytes, durably records the returned strong target revision,
verifies the original UUID/unchanged backup, then conditionally deletes only
the original pointer. It verifies source absence and cleans only its captured
sidecar and empty wrapper; unknown existing targets are never adopted. A lost
source DELETE reply can confirm exact absence, but cannot justify repeated
DELETE of a present/new occupant. All descendants and their encrypted content
addresses remain untouched. The final pointer receipt is bound to the
immutable operation and both queue tracks; old projection-token cleanup does
not rewind a later accepted move. The optimized proof does not enumerate
mutable hash-content directory members (only verify the fixed authenticated
backup and pointer/wrapper proof).

Pending parent-tree deletion now captures all intersecting typed MOVE-in,
MOVE-out, and internal moves by accepted stable parent UUID membership and
explicit source/target paths. It persists a dependency on each precise
operation/generation/sequence. Outgoing roots are not members of the
deletion plan and their new targets are never unlinked. An initial physical
whitelist permits only explicitly recorded old/intermediate direct entries
inside accepted parent content directories, with **zero actions** for those
paths. Incoming members remain deferred until their exact destination
receipt. Once all predecessors are confirmed, final complete proof must
match every frozen member and contain no unknown remaining path. This final
proof is separately made durable before the first physical DELETE, even if
no visible child originally required a deferred proof. Exact per-operation
MOVE permits allow only the captured hidden parent chain; there is no generic
pending-delete ancestor bypass.

The ordinary file MOVE into a hidden target stores the full captured prior
hidden-owner token set and exact target release operation edges. VFS
projection permits only captured matching retired or still-hidden owners,
rejects newly hidden/unrelated owners, and does not reuse their stable IDs.
The worker requires every release predecessor confirmed and target physically
absent before publication; a foreign object appearing after release cannot
be overwritten. An uncertain old DELETE holds the new MOVE across restart,
while unrelated files remain actionable.

Isolated v21 actual legacy VFS matrix passed typed mkdir and prior root delete
while child PUT was dispatched, same-name independent root recreation, folder
MOVE during claimed child writes with unchanged UUID/hash, prior-slot mkdir
and queued A→B→A, MOVE-out preserving escaped bytes, MOVE-in before root
deletion, long shortened-name MOVE/modify/delete, exact hidden target
release, and independent sibling progress during unresolved prior DELETE.
A separate full default/OFF regression sweep and six-protocol isolated
physical application matrix remain mandatory before feature release.

### Excluded prior-delete owners (v23 candidate)

A later root delete captures only the visible accepted owner of each path. Every
still-hidden earlier file or subtree member has an independent descriptor:
stable/object identity, parent/name/path, exact old root token, operation,
generation, monotonic acceptance sequence and old root identity. It contributes
an explicit predecessor edge and (where not already an expected visible entry)
a read-only initial membership allowance. It contributes **no physical deletion
action** to the later root. Same-path new owners retain their own generation
receipts; no path-key ownership transfer is permitted. Before the later root
first writes, every excluded owner must have exact confirmed prior deletion and
retired local metadata, with a fresh complete physical proof matching frozen
settled actions. Missing or unverifiable evidence remains held. This also
keeps old nested subtree deletion independent of a newly created same-name UUID.

Compatibility-path delete now refuses attempted, retrying, conflicted, independent
move/delete and protected-receipt mutations before any local cache removal. An
explicit linked WAL cancellation must prove exact still-never-dispatched
authority before acceptance and actual exact cancellation afterward. An unknown
prior operation is not made harmless by a reset startedAt or a lower retry timer.

### Explicit preview boundary: historical unknown excluded-owner state

The currently verified outer-directory admission accepts a retained hidden
prior deletion in committed, sending or confirmed authority state. If that
older deletion has already reached an unknown/failed authority state before
outer-root acceptance, this exact combination is conservatively refused
without retiring older local identities or removing pending payload. An
already admitted outer root still waits for exact prior confirmation, including
if its earlier dependency becomes uncertain later. This is not claimed as
uninterrupted admission for unknown/failed historical deletes. Extending that
case requires an explicit fixture for lost receipt before acceptance, cold
reopen and confirmation/withheld-proof behavior, not a broader path-based
matching rule.
