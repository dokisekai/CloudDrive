# CloudDrive 目录结构、列表缓存与 Finder 增量展示

2026-12-24。目标是让已访问的目录在慢网、断网、应用重启时依然能够快速浏览，远端刷新与本地展示分离；保留现有 Cryptomator 格式、身份、事务队列、条件写和删除证明。不改变 macOS 管理的文件正文缓存，不在保险库新增私有元数据。

## 1. 同类产品的可验证设计

| 方案 | 可验证机制 | CloudDrive 借鉴 |
| --- | --- | --- |
| 开源 [rclone VFS](https://rclone.org/commands/rclone_mount/) | 目录元数据缓存与正文缓存分离；目录 TTL，内部修改即时更新/失效，支持的后端轮询变动 | 按目录缓存、按需刷新、避免每次进入重复请求 |
| 开源 [Nextcloud Desktop discovery](https://github.com/nextcloud/desktop/blob/master/src/libsync/discovery.cpp) / [同步引擎](https://github.com/nextcloud/desktop/blob/master/src/libsync/syncengine.cpp) | 通过本地 journal、文件系统、服务器状态识别变化、冲突 | 用已有 SQLite、版本/身份、操作队列对账，不把缓存缺失视为删除 |
| 开源 [Syncthing](https://docs.syncthing.net/users/syncing.html) | 文件索引数据库；监测事件与定期扫描互补 | 变更通知优先、独立扫描兜底，不持续遍历冷目录 |
| 商业 [Dropbox API](https://docs.dropboxapi.com/dropbox-api/docs/detecting-changes) | 分页列表，cursor 追踪变化，longpoll/webhook 通知 | 完整初始索引、持久游标、增量应用变更 |
| 商业 [OneDrive Graph delta](https://learn.microsoft.com/en-us/graph/api/driveitem-delta?view=graph-rest-1.0)、[Google Drive changes](https://developers.google.com/workspace/drive/api/guides/manage-changes) | 变更页与续接令牌，令牌过期重新建立基线，显式移除记录 | 游标仅在完整结果提交后推进，过期重建；不将权限或丢失访问误认作实际远端删除 |
| [Apple File Provider](https://developer.apple.com/documentation/fileprovider/tracking-your-file-provider-s-changes) / [系统枚举与 working set](https://developer.apple.com/documentation/FileProvider/defining-your-file-provider-s-content) | 枚举目录及工作集，持久同步锚，通知后枚举变更；系统管理 dataless 与 materialized 内容 | 保留现有 sync_change_log、v3 anchor、身份退休 outbox、系统控制下载与释放空间 |

闭源产品列的是公开 API 合同，不声称掌握其私有客户端索引实现。CloudDrive 六种标准协议不都提供通用的变更游标，不能模拟不存在的服务器能力。

## 2. 完整架构与时序

1. 逻辑目录：每库稳定对象 ID 与父目录 ID；Cryptomator 仅在实际访问时定位对应 d/ 密文目录，读取名称和必要指针，不提前递归下载子树。
2. 本地持久索引：已有 VFS SQLite files/directories + sync_metadata + queue/WAL 保留权威逻辑数据。目录展示快照只存稳定目录 ID、最后成功时间和稳定成员 ID 见证；不重复保存整份文件属性或正文。不可信、未知、完整空目录、可信有内容、过期明确区分。旧库不因升级清空或重建。
3. Finder 第一次进入未知目录：只请求这一层，若失败不返回伪空。成功完整且可对账才写目录快照。
4. 再进入已知目录：读取本地索引、同步状态叠加并立即完成枚举，45 秒内默认不拉远端。过期仍显示可信索引。当前目录成员变化时，接受新索引内容前必须确认原成员的稳定身份退休或相同身份已迁入其他父目录；不能仅凭本地行缺失消掉旧图标。
5. 远端后台刷新：先完成 Finder 枚举，再有界启动网络请求。相同 provider/目录合并在途请求，独立目录每库最多四路；失败重试至少间隔 15 秒，冷目录没有常驻递归轮询。网络故障保留原可信索引并报告不可用。实际 TTL 和退避应在性能验收后调整，不能把 TTL 当作删除证据。
6. 事务对账：原有 namespace / WAL / stable identity / remote revision 规则继续负责新增、修改、复制、移动、删除。刷新开始前记录基线，不能覆盖开始后受理的变化；远端缺失只有经实际完整版本证据才能退役。后续本地变更与源目标父目录更新保留原事务链。目录快照不是破坏性操作或传输成功证据。
7. 增量展示：远端对账提交后写 sync_change_log，通知实际目录与 working set。Finder 从已保存 sync anchor 消费变更；过期/不完整增量时，重新枚举对应目录，不重新挂载、清理全库或自动驱逐下载。显式在线浏览/一致性检查仍直连服务器，不回退为“在线正常”缓存结果。
8. 读写隔离：缓存读使用不恢复 journal 的非阻塞短租约。遇到同步提交竞争，返回可重试错误保留系统既有展示，而非等待远端网络或公布不可信目录。SQLite 本地读取仍有实际成本；大目录优化依靠索引和分页而不是宣称绝对零延迟。远端网络 IO 不能包含在本地展示的读取租约中。

## 3. 分级缓存与容量

- macOS：系统占位、已下载/移除下载、正文内容；CloudDrive 不创建第二套长期正文缓存。
- CloudDrive SQLite：目录结构及可信成员、同步状态、待上传暂存。冷目录索引长期保留，退出进程不丢最后成功记录。不允许清理未确认上传、事务或稳定身份来制造测试通过。
- 进程内：短期请求去重与刷新调度，进程退出可以重建。
- 远端：各协议的可信元数据、实际密文、条件/版本操作。支持服务器游标时才能接入真正增量，不增加云端私有索引。

## 4. 分阶段实施和验收

- 第一阶段：六协议共享列表完整性契约；区分部分加密目录指针和完整列表，持久完整快照；同目录共享刷新；缺失无证据保留。
- 第二阶段：Finder 缓存优先与异步通知；非阻塞读取；状态索引查询代替每次遍历全部同步元数据。
- 第三阶段：已实现原生每页 256 项稳定顺序交付、按枚举器冻结的页面快照、翻页增量起点与退休事件重放保护、批量当前键稳定身份查询，以及去除 v1 冗余整目录 JSON 历史。系统 working set 使用本地索引，活动目录枚举器负责有界后台刷新并在失效时取消。未知过期页令牌拒绝并重新枚举，不发布空目录。
- 性能边界：现有分页先建立当前层内存快照，然后分批交付给 Finder，而不是逐页进行 SQLite 流式查询或逐页网络读取。缓存目录只查询当前层与待处理状态索引；全局 working set 仍使用持久索引。极端十万级单层目录的数据库流式分页和真实性能指标须另行压力验证，不能把其宣传为已经完成。

验收覆盖：未知与可信空目录、冷/热/过期目录、重启、同目录并发合并、不同库隔离、慢网下原生枚举先完成、租约竞争、暂时无法读指针、远端权限/网络失败、同名重建、局部移动、未确认写入、真实目录删除后正确退休、深层目录、大批量列表；验证同步 anchor 仅提交持久增量。另验证在线管理界面仍真实访问远端，以及不触发文件下载、清理或生产库变更。

所有新实现须经过定向回归、完整核心与六协议真实隔离服务、实际签名安装后的 Finder 枚举与增量验证。当前验收进度（2026-12-24）：
- 首轮完整核心 183/183；新增完整分页与退休重放专项 5/5，目录专项累计 28/28（原有 9 + 新增 19）。
- 六协议隔离真实服务器能力 331/331 + WebDAV 专项 31/31，合计 362/362。
- 慢网络注入 2 秒期间，标准 File Provider 枚举观察器先返回本地可信目录。模拟 1000 项目录的本地索引访问约 36ms，零远端请求；520 项冻结视图分 256/256/8 页，翻页中新写入的变化仍留在锚之后。非阻塞租约竞争、未证明消失项拒绝发布、已验证移动的稳定身份均通过。这些属于隔离回归，不冒充真实 Finder GUI 计时。
- 最终同源全量回归：默认机制 183/183，开启时间线 186/186，均通过。Build 39 通用（arm64/x86_64）验收包已完成编译和签名验证。
- 01:52（UTC+8）确认空闲并通过项目安装脚本安装 build 39，app 与 File Provider 扩展均为 39，双架构签名验证通过，build 38 应用保留经校验的回退归档，未重置数据库。
- 真实 Finder：WebDAV 隔离服务器 01:53:34 暂停，实际请求超时；原父目录 4 项、嵌套子目录 2 项在原生窗口内返回、重新进入，项目名称/个数一致。01:54:11 恢复，HTTP 401 正常响应。该证据验证系统展示在网络不可用时保持正常，不将 Finder 自有目录缓存误当成 CloudDrive 缓存命中计时；缓存优先的具体路径由同源原生枚举 observer 专项验证。
- 真实增量：新建专用 WebDAV 测试目录，Finder 原始 1 项；保持窗口打开，通过挂载新增第 2 项，实际展示两个文件；新增文件远端确认 OK（38 bytes，31ms），本地 SHA-256 已核对。六个实际隔离挂载根目录枚举均正常。
- 安装 build 39 后，S3 实际挂载六类对象 × 六种文件操作的全部阶段通过，最终 18 个文件、40 个目录、零错误；各阶段真实密文清单、身份和内容校验由矩阵脚本保留。此轮没有重复 build 37 的全部 216 个原生手势，也没有将挂载脚本称为 GUI 测试。
- 外部变化实机反例：01:56:40 将刚刚确认的唯一测试文件密文暂移至隔离备份，直到 01:58:19 原生 Finder 已访问目录仍显示旧条目；01:58:25 原路径按原 SHA-256 恢复。说明仅依赖枚举器的活动生命周期不足以保证外部变更可见，必须补充与枚举器生命周期解耦的近期目录刷新。外部刷新尚未验收，不提前发布。

### 外部变更调度补强（build 40）

- 域级近期目录提示与活跃枚举器生命周期解耦，按稳定 ID 每库最多 8 个，10 分钟未发生访问自动过期；File Provider 重新启动时由 root/working set 回调恢复。真实目录展示、目录项查询和已提交命名空间通知可记录访问提示；轮询本身不续期。每 30 秒后台检查，继续受 45 秒列表 TTL、15 秒失败退避和每库最多四路远端刷新限制。未访问目录仅按需枚举；长时间无访问不承诺固定延迟的外部实时通知。
- 活跃提示被限定数量和时效、重启和保险库隔离、工作集和废纸篓不作为远端轮询目标，三项新增回归均通过，目录专项 31/31；Finder 状态和元数据路由共三个专项通过。与上游 Finder 状态修复无冲突合并，最终同源默认 183/183、时间线 186/186，build 40 通用签名包验证通过。02:11 已安装，外部变更实机复验见后续记录。

### Build 40 live observations and build 41 correction

- Build 40 was installed at 02:11 CST; both application and File Provider extension signatures and build numbers verified. Actual S3 mounted six-shape/six-operation matrix passed (18 files, 40 directories at final stage, zero errors).
- WebDAV: at 02:11:26 an exact, confirmed synthetic ciphertext was staged outside the isolated vault. By 02:12:16 the still-open Finder window automatically displayed 2 of the original 3 items without navigation or manual refresh. The unchanged ciphertext was restored at 02:12:30, but its entry did not reappear promptly. The reproduced cause was a fresh VFS stable identity with a deleted sync_items index row; routine enumeration correctly refused to resurrect that index key.
- Build 41 explicitly admits a confirmed reappearance only after a complete listing and exact current remote presence, settled tombstone and no unresolved object/path operation. Ordinary enumeration cannot resurrect a deleted row. Managed vacant slots receive an independent owner only if the captured slot revision, zero hidden owners and no reservation are still verified. Historical retirement and tombstones remain; new stable IDs generate an added event. Repeat listings preserve the new identity.
- The ten new positive/negative readmission assertions, directory cache 31/31, enumeration persistence 41 checks and anchors 60 checks passed in four suites. Final same-source regression passed 183/183 default and 186/186 timeline suites; six-protocol validation passed 331/331 plus WebDAV 31/31 (362/362), and the signed universal build 41 was installed at 02:29 CST.
- User's confirmed scope: single-device use first. External changes need eventual correctness rather than near-real-time multi-client synchronization. Keep the recent-directory refresh bounded, do not recursively poll cold directories, and use full or incremental consistency scans for wider review.

### Final installed cache acceptance (2026-12-24, build 41)

- 02:29 CST: signed universal app and File Provider extension version 41 installed; previous build 40 preserved in a tested rollback archive; no database reset.
- 02:30 CST: the exact previously restored WebDAV test file appeared again as cloud-only in the same Finder window after a local test addition, with all four entries present. A real materialized read verified original plaintext SHA-256 and untouched original ciphertext SHA-256; the other original files matched their recorded SHA-256 as well. This closes the build 39/40 observed failure; it is eventual refresh, not a real-time guarantee.
- Build 41 S3 mounted operation matrix: all six phases passed for six object shapes, final 18 files/40 directories and zero verifier errors, preserving source and ciphertext expectations. Prior WebDAV actual offline navigation and six mount smoke were also verified; the historical 216/216 native GUI matrix remains historical, not rerun on build 41.
