# 标准协议候选验收（2026-12-22）

> 历史设计及候选测试记录，当前实现、资格与实际验收结果以 [标准存储驱动合同](../../architecture/storage-driver-contract.md) 为准。

生产支持仍为 WebDAV；百度原生接口频繁限流，于 2475e69 停用。其他候选驱动不得仅凭连接成功而启用。历史库的配置、缓存和待上传队列保留，不自动将其迁移到其他协议。

## 真实服务器结果

全部使用 测试 Mac 的临时 loopback 测试服务与随机合成对象，不使用真实用户网盘、账号或生产容器。

| 协议 | 服务端/当前驱动 | 结果 | 发布 |
| --- | --- | --- | --- |
| WebDAV | 既有生产驱动及隔离回归 | 继续作为当前唯一可用协议；完整回归需绿灯 | 保持 |
| S3 兼容协议 | rclone serve s3 本机隔离服务 | 16/16：连接、目录、原子新建、旧版本拒绝、二进制读取、逐字节上传证明、Range、替换、条件删除、单对象移动、并发新建、Cryptomator 独立解密与加密目录删除 | 候选，未启用；仍需多实现（原生 MinIO/AWS）、大文件、错误恢复和 Finder 集成验收 |
| SMB | 临时 Alpine Samba 4.21.9，Mac NetFS 直接连接 | 7/12，真实挂载/列目录/普通下载通过；强修订、全内容上传证明、旧版本 Range、条件替换、移动删除未通过 | 不启用；优先解决共享卷身份、客户端间独占句柄及版本证明 |
| FTP | rclone serve ftp 本机隔离服务 | 2/12，连接和列目录通过，URLSession 上传与安全同步语义未通过 | 不启用 |
| FTPS | 现有 FTP/FTPS 驱动共享不足 | 未做真实 TLS 服务端测试 | 不启用 |
| SFTP | 尚无原生驱动 | 需 SSH 主机密钥验证、权限、重试、锁/条件变更设计 | 不启用 |
| NFS | 尚无原生驱动 | macOS 通常由系统挂载；跨客户端一致性/权限待设计 | 不启用 |

复现：`./scripts/probe-standard-protocols.sh`（需要 rclone；`CD_PROTOCOLS=s3` 只执行 S3 探针；可通过 `CD_TEST_SMB_PORT` 指向专用 loopback Samba 夹具）。脚本仅使用合成凭据，销毁临时文件和测试服务器；失败非零退出。

## S3 候选已完善

- SigV4 路径/查询按 UTF-8 百分号转义，签名涵盖条件头；XML 引用实体解码并保留强 ETag 引号。
- 新建 PUT 使用 If-None-Match，条件替换/删除使用 If-Match；读取校验实际返回版本，Range 校验长度和 Content-Range。
- HEAD 获取完整对象版本；逐字节校验上传，非大小推断。限制校验下载大小。
- 单对象移动为可验证复制与条件删除；它**不是服务器原子重命名**，失败保留源内容或返回不确定状态。不递归盲删对象前缀；仅删除已证明为空的目录标记。独立密码/密钥不参与测试。
- 仍需明确禁止未通过能力探针的 S3 兼容实现，完成对象前缀、Unicode、分页错误、断电与失败恢复、长名称、真实双端 File Provider 全生命周期和客户端性能验证。不能仅以 rclone 服务器通过代表所有 S3 供应商。
- SMB 当前 NetFS 挂载拒绝不明的主机/端口/账号复用与越界路径；拒绝未具备原子版本保护的替换写入。需要独立 SMB 协议会话及服务器锁/原子操作支持才能启用。
- FTP/FTPS 不作为优先同步使用对象，不使用已弃用的 FTP URLSession 上传来冒充完整后端。SFTP 与 FTP 不同，需独立实现。

参考：
- [AWS S3 条件请求](https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-requests.html)
- [AWS S3 条件写](https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-writes.html)
- [Microsoft SMB2 CREATE Request](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-smb2/e8fb45c1-a03d-44ca-b7ae-47385cfd7997)
- [Apple TN3151 Networking APIs](https://developer.apple.com/documentation/technotes/tn3151-choosing-the-right-networking-api)

### v22 frozen pre-release protocol/transfer gate (2026-12-23 local)

A frozen copy of the integrated v22 test executable was used, SHA256
`a9e2db85e493cd60ff54073a89403e3c9feb86c69537a02c0efc360852d363f3`.
All three protocol stages independently verified the same pre-signature
executable bytes and ran in a signed disposable sandbox with no production
App Group. No shared SwiftPM rebuild, installed application, or production
vault was used. Evidence directory:
`/tmp/clouddrive-v22-six-protocol.EXAMPLE`.

- Full actual isolated protocol gate: EXIT0; WebDAV 52, S3 52, FTP 53,
  FTPS 59, SMB 57, NFS 54, two Registry checks, plus 31 WebDAV live-server
  checks (360 checks total). All six phased ordinary/shortened name file
  migrations, encrypted independent-client content, and physical cleanup
  cases passed.
- 16 MiB + 37 byte transfer gate: EXIT0, 12/12 (two per protocol);
  independently verified upload/download content revision, exact full
  bytes, real progress, disjoint random reads, EOF clipping, and stale
  rejection. Direct random-access capability remains WebDAV/S3; FTP/FTPS,
  SMB and NFS advertise verified segmented assembly, not unproven arbitrary
  direct partial access. All six abstract random reads passed.
- Concurrent shared-client stress: EXIT0, 18/18 rounds (three rounds for
  each of six protocols, four simultaneous upload/download workloads,
  random reads, stale destination protection, conditional cleanup).
- Supplemental assembly, File Provider download, throttled HTTP upload,
  WebDAV/S3 actual Range wire, FTP/FTPS native REST range, and SMB/NFS
  direct range/cancel/disconnect/source-change stages: seven EXIT0.
- NFS pool fault/recovery retest with frozen v22 lower-layer module and
  native bridge hashes: four checkpoints passed, including 6,000 shared
  client stat operations, four interrupted destination-preserving downloads,
  reconnected pinned full/range reads and confirmed fixture cleanup.
  Evidence: `/tmp/clouddrive-nfs-pool-recovery.EXAMPLE`.
- Three main phases ran from 18:44:14 through 18:46:56 UTC. Detailed logs,
  per-phase exit status, hashes and progress counts were retained in the
  evidence directory. WebDAV/S3 throttled upload cases observed 11 and 15
  intermediate callbacks with completion only after verified receipt.

The one-click `scripts/test-transfer-contract.sh` and underlying
`scripts/test-storage-protocols.sh` now both accept
`CD_TEST_PREBUILT_RUNNER=/path/to/CloudDriveTestsRunner`, including the
sandbox mode, so a frozen accepted candidate can be tested without
rebuilding a changing shared workspace. The separate native range probe
also accepts `CD_TEST_NATIVE_BRIDGE_ROOT` for immutable bridge copies.

These results are an early v22 gate, not evidence for subsequently changed
sources. The final integrated candidate still requires its own same-build
acceptance and installation approval.

### v24 intermittent isolated UNFS3 failure and cold-mount mitigation

The frozen v24 executable SHA256
`84bd2f5e9fa5a2b2fa36535761157e9d928e9468acfe8403e429fbfaabef8db5`
passed the complete six-protocol full gate (360/360), transfer 12/12,
all seven supplemental transfer stages, and NFS pool pause/reconnect
4/4. However, the parallel stress gate failed at NFS after 15/18 rounds;
the original failure is retained and is **not** counted as a pass.

- Initial stress evidence:
  `/tmp/clouddrive-v24-six-protocol.EXAMPLE` and
  `/tmp/clouddrive-nas-failure-evidence.EXAMPLE`.
  Docker lifecycle events show the dedicated UNFS3 0.10.0 fixture exited
  status 1 and was auto-removed after 82 seconds, without a kill/stop/OOM
  event. The initial auto-remove lost its server log; this limitation is
  explicitly retained.
- A fresh retained NFS-only signed sandbox with the exact v24 binary
  reproduced the failure. Server log explicitly states `segmentation fault`,
  exit 1 and OOMKilled=false. Native traces report POLLHUP, errno 14/5
  exclusively during `stage=mount`, before any dispatched file mutation.
  The retained physical fixture has no uploaded files. Evidence:
  `nfs-stress-retained.DyRi8m` under the v24 evidence directory.
- Three additional original/exact, fresh signed-sandbox stress executions
  yielded one further server segmentation fault, and two complete successful
  runs with three four-client concurrent rounds each:
  `nfs-v24-exact-repeat.DWBayn`, `NEYU3A`, and `tnYxO0`.
  Including the initial failure and retained reproduction, the five observed
  original runs are three fixture crashes/two successes. These were mount
  failures, not permission to retry a dispatched mutation.
- Four repetitions each of raw cold-parallel, serialized, and warm-first
  mount/read-only probes passed. Actual signed Swift read-only cold/warm
  controls also passed; instrumented parallel and serial bridge stress
  variants passed two complete executions each. Consequently the exact
  internal server-crash cause is not proven merely by concurrent mount
  activity. A temporary bridge with **only** serialized mount establishment
  (no added diagnostic output) completed four fresh full stress executions
  (12/12 rounds), evidence `nfs-serial-uninstrumented.b8fEri`. Combined with
  original intermittent failures, this supports conservative mount
  throttling, but does not claim to eliminate an upstream server defect.
  Retained fixture live stats showed low single-digit MiB memory and one PID;
  actual failed containers report OOMKilled=false.
- Original v24 additionally recovered after actual stop/start of the same
  isolated NFS container with its data retained: four interrupted downloads
  preserved prior destinations, the original client remounted, exact strong
  revision full and range downloads matched, and conditional cleanup
  completed. Evidence `/tmp/clouddrive-nfs-pool-recovery.EXAMPLE`.

The narrow client defense is to allow only one in-progress mount creator
per immutable NFS transport instance. A completed mounted session remains
borrowable while another context establishes a mount; the four-context
RPC limit is unchanged. The creator reservation is released exactly once
on successful establishment, failure, or cancellation, and waiting
borrowers stay asynchronous. A cancellation during a failed mount is still
predispatch; no unknown write is replayed. The test-only cold pause/cancel
probe asserts one creator in flight, recovery of four cold callers, and
continued verified reconnect behavior. Formal final candidate results must
be tested independently rather than inferred from the temporary bridge A/B.

### Final v28 actual protocol gate and residual UNFS3 fixture defect

Frozen signed sandbox runner SHA-256
`cc372628a581f5e295973aa597e9487f5b6a6210c0f9251f94092718d6433409`,
evidence `/tmp/clouddrive-v28-final-protocol.EXAMPLE`:
**360/360 full (329 ordinary + 31 WebDAV live), 12/12 transfer, 18/18
concurrent stress, seven supplementary download/upload loopback groups**.
All final gate commands exited zero. Four independent additional NFS
stress fixtures produced three complete successes and one upstream
UNFS3 0.10.0 segmentation fault. This residual failure is not discarded
or counted as a pass. The new pool trace proves a maximum of one
in-flight mount creator while four mounted RPCs remain concurrent.
The failing NFS fixture crashed during an already-dispatched staging
write (errno 14; subsequent mount errors); server exit 1, OOMKilled=false.
It retained exact external transaction staging and lock-owner
files, with zero published final vault files. Its unchanged physical
evidence, hashes, complete server events/logs and native trace are
available under `nfs-stress-3.7W8Ud6` and
`nfs-crash-physical-evidence.json`.

The v28 cold-cancellation and reconnect experiment exited zero:
one creator/reservation, creator and waiting borrower cancelled, four
new cold callers succeeded; 6000 shared-client stat requests; four
interrupted downloads preserved destinations; exact revision full and
range reads recovered on the same client. Evidence
`/tmp/clouddrive-nfs-pool-recovery.EXAMPLE`.

A separate actual-write fault experiment linked the frozen v28 objects
and bridges, stopped only its newly allocated isolated NFS server
after receiving the initial real staging-byte callback, and restarted
that same server without any replay. The source is a deterministic
16 MiB file; exactly 65,536 bytes persisted in its external stage,
SHA-256 `4b640d85ab3ba30fd02c9fc9db4a8928f416322ad27022ea58a65aaee68a4df2`,
byte-for-byte the original source prefix. The 36-byte lease owner
and staging bytes were unchanged across restart by physical tree diff.
The original NFS client performed only read-only final target absence
and directory listing checks after restart; no published final file,
no replay, local source preserved, and the log explicitly recorded
"Remote lease recovery pending; unverified lock retained." Evidence
`unknown-write-restart.8F62mr` under v28. Reusable isolated probe:
`scripts/test-nfs-unknown-write-recovery.sh`, fixture
`Tests/Fixtures/NAS/NFSUnknownWriteProbe.swift`.
This proves lower-layer conservative failure handling, not automatic
repair of an uncertain dispatched write or UI-level receipt proof.

Local cached server images did not include an alternative Ganesha or
Debian/Ubuntu fixture. Official Debian trixie-backports offers ARM64
NFS-Ganesha FSAL_MEM (packages.debian.org/trixie-backports/arm64/libs/nfs-ganesha-mem);
this backend is in-memory and therefore cannot provide equivalent
persistent stop/start evidence. A separate persistent NFSv3 Ganesha
fixture would require its own trusted package image, independent
mount/NFS-port mapping and backing filesystem. No alternative was
installed or claimed tested in this gate. The current results establish
safe client behavior and normal six-protocol functionality, not
elimination of the third-party UNFS3 segmentation fault.

### Installed build31 isolated NFS live-matrix precondition

The installed application and File Provider were exercised against ONLY
the authorized `CD-Live-NFS` test vault, using a new synthetic run
`CD-concurrent-b31-stress-1797967010` (28 files, ten distinct move/copy
shape groups). Prepare completed successfully and all local hashes/sizes
matched, but the independent clean baseline gate exited 1. Evidence:
`/tmp/clouddrive-b31-nfs-matrix.EXAMPLE/manifest.json`,
`baseline.log`, and `prepare.log`. Over 55 status samples spanning the
180-second window, all 84 tested file/directory identities remained
not uploaded, not uploading, not excluded. All 84 exact owner IDs were
known; each had one legacy row unstarted/retry 0, WAL committed/retry 0,
namespace authority committed/attempted 0, with exact links. None of the
28 expected ciphertext fingerprints existed in the physical server vault.
The enclosing run directory itself also had exact committed/unattempted
authority (operation 9FCF9AE4-2350-4939-8257-B1DCC9F212EC). The isolated
NFS server remained running, no OOM/segfault; a transient external lock
was observed then disappeared without intervention. This is a real
unstarted baseline blocker and not evidence of failed remote NFS writes.
No subsequent matrix move/copy mutation, large-file test, automatic
replay, queue edit, or lock cleanup was performed. All local prepared
data and diagnostic evidence remain intact for consumer investigation.

### v29 repeat: same lower-layer objects, observed SMB contention

Runner SHA-256 `1ac73f12b7333db873209459bbe17002e736576bedc10421b6b562902cd63cf8`,
evidence `/tmp/clouddrive-v29-six-gate.EXAMPLE`.
All nine standalone lower-layer objects matched their v28 object hashes
exactly; identity evidence under the v29 protocol recovery directory.
The 12/12 real transfer and seven supplementary transfer groups passed;
an independent NFS stress completed 3/3 and the cancellation/reconnect
probe passed all five assertions (evidence
`/tmp/clouddrive-nfs-pool-recovery.EXAMPLE`).

The initial concurrent all-protocol stress stopped after 12/18, with
WebDAV/S3/FTP/FTPS each 3/3 and SMB reporting HTTP-style 423
`Remote lease busy; unverified locks are never removed`.
SMB server was still running, no OOM. Two fresh SMB-only independent
repeats also hit 423, one after 2/3 successful rounds, another before
its first complete round. Evidence SMYxp4, 6kjtDb and ZNvstx under
`/private/tmp/clouddrive-nas-failure-evidence.*`. The prior fixture's
SMB auto-remove prevented retaining its actual owner; that limitation
is explicit. This is a separate finding from the UNFS3 crash.

A deterministic, separate isolated SMB contention experiment using
the same verified lower-layer object bytes (evidence
`smb-contention.C4UArV` under the v29 directory) proved the
pre-dispatch 423 behavior for a normal active lock: owner token
AE3C7BFB-B755-4B84-BA29-8EEBF4209A9B created at
19:33:10.495Z, a real 65,536-byte stage, no final files. After
5.152 seconds the contender received the expected 423. Physical
owner token, creation time, stage path and size were unchanged, no
contender staging or final path. After allowing the actual owner to
complete and release normally, a separately initiated contender
operation re-proved target absence, wrote conditionally, and both
strong-revision/complete content checks passed. No unknown remote
lock was cleared, no previously dispatched mutation replayed.
This is independent safe-retry evidence, not a pass for the failed
four-way stress. Four uploads in the original test all use the same
client instance and contend for the external lease whose wait limit
is five seconds; an eventual possible fairness optimization is
client-local cancellable bounded FIFO admission BEFORE remote lease
acquisition, preserving cross-client/unknown-lock policy and read
concurrency. No such product change made in build32.
The exact v29 full gate subsequently completed all 360/360 checks,
329 protocol + 31 live WebDAV checks (EXIT 0 at 19:34:54Z), including
six-protocol long-name migration and independent ciphertext proof.
A separate complete quiet-system stress repeat was started only after
this full gate and the distribution signing build had finished.

The unchanged quiet-system full stress repeat completed **18/18** in
57 seconds, EXIT 0 at 19:35:51Z, including SMB and NFS each 3/3
four-way shared-client rounds (`quiet-stress.log`, `quiet-stress.rc`).
No test thresholds, safety preconditions or product code changed.
Consequently the complete v29 normal-load protocol gate is evidenced,
but the three original SMB 423s during parallel load remain real
bounded pre-dispatch contention observations, not discarded failures.
The independent deterministic contention test establishes safe refusal
and a separately verified new conditional operation after actual lease
release; it does not establish absence of timeout at arbitrary load.

### Installed build32 NFS matrix: local execution passed, remote convergence not proven

The same build31-prepared fixture `CD-concurrent-b31-stress-1797967010`
was NOT recreated. Build31 evidence was copied intact before a new
build32 baseline. The new independent baseline exited zero (84/84
confirmed, exact initial 28-file local content and physical ciphertext
fingerprints, both queue tracks clean). The actual POSIX ten-group
matrix executed locally, EXIT 0, recording 467 events: 150 file
creations, 69 replacements, 78 file deletions, four subtree deletions,
18 renames, ten root-group operations and observations. Data was
retained in the isolated NFS vault after the experiment.

The final 180-second readiness window checked 219 file/directory paths
and ended at 64 confirmed, 155 pending, queue not clean. A single
terminal strict verifier exited 1. All 106 final local cleartext
file size/hash comparisons, all 80 old-path absences and all 46
expected stable identity rules passed. However there were 260
verification errors: 155 unconfirmed items, 103 physical remote
ciphertext/directory discrepancies, and two explicit renamed-file
ciphertext basenames still not moved. The latter two paths belong to
move-single-directory and move-mixed. Exact queue evidence captured
155 committed WAL rows; namespace authority 149 committed/unattempted,
six sending/attempted; legacy 152 never retried, three retry count
one, none marked started at that specific final sample. The real NFS
test server remained running without observed segfault/OOM.
This is an unresolved real remote convergence gate, NOT a passed
end-to-end matrix.

Uncovered evidence is separate from those failures: no stable ID had
yet appeared during the 88 instantaneous A/B/C/D generation
observations across 22 lanes; all 15 supposed pre-dispatch cases
lacked exact durable never-dispatched evidence at observation time;
pending was observed for five copy groups but not the five move
groups. Directory pointer exact proof was incomplete. Therefore the
system may have coalesced rapid local generations before accepting
them, and cannot be credited with executing each generation remotely.
No confirmed-content eviction was attempted, because data was still
pending. No large-directory follow-on fixture was started to avoid
competing with live recovery. No queue row, staged data, or remote
lock was manually removed/replayed. All evidence and exact manifests
remain in `/tmp/clouddrive-b31-nfs-matrix.EXAMPLE`
(`build31-failed-baseline-manifest.json`, `build32-baseline.log`,
`build32-local-execution-manifest.json`, `build32-readiness.json`,
`build32-strict-verify.log`, `manifest.json`).
