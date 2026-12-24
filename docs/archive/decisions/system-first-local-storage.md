# 系统优先文件存储改造（1.4 开发草案）

## 目标与禁止事项
- macOS File Provider / Finder 管理已物化文件、按需下载、保留下载和释放空间。应用不长期留第二份已确认干净的明文。
- 长期保留目录/身份/版本/同步元数据；仅待上传、离线、排除同步、冲突尚未解决的不可替代的字节需要独立持久保护。网络请求的快照/分块只是短生命周期临时文件；绝不能在文件正在读取或尚未确认同步时删除。
- 旧 10 GiB 是应用自己的固定内容缓存额度，而非远端或 Finder 文件大小上限。改造迁移期保留旧设置仅管旧缓存；最终取消该固定容量选项，系统负责空间回收，CloudDrive 自身只检测暂存所需可用空间与告警，不禁止大文件、不自动清理未确认 payload。
- 不主动清理旧缓存、旧缩略图或实际用户数据；先证明每份候选内容确已远端提交且无本地写入、冲突、队列、排除同步、读写租约；不得因移除内部副本调用 Finder evict。无架构层绕过权限或使用未经验证的本地路径。

## 实施顺序
1. 真正正常完成的 Finder full/partial 下载只向系统交付已验证内容，不再发布 Cache/Files 或 Blobs；旧已验证缓存仍可读，不删除。Pin 只改变 NSFileProviderContentPolicy，由系统调度，不另取全文件。
2. 统一 Finder 物化状态和 App 的本地显示（系统负责原生云朵，状态区分远端确认/本地物化），无需缓存路径作为下载证据。真正版本变更和本地编辑保护保持。
3. 所有上传路径：正常确认完成后不创建新 clean cache，已接受快照由真实 journal/WAL 持有，确认并无引用后回收。离线、冲突、忽略/排除文件继续单独持久保护。直接上传/应用内预览也需区分系统文件和临时只读交付；不得向用户虚报已下载。
4. 安全迁移旧 cache：仅明确干净内容、无共享引用、无写入/读取 lease 时独立回收应用副本，不触发系统逐出；元数据保留下载策略。未知/历史/未确认不动，审计 dry-run 优先。UI 取消 10GB fixed 控制，明确系统存储和安全暂存占用。
5. 验收：六协议、全量可靠性、并发与断网恢复、上传崩溃恢复、旧缓存迁移、Finder 已物化文件二次打开无网络/无写操作、移除下载、Pin/unpin、部分下载、>10GB 文件、磁盘不足、明文留存检查。新版签名与本地包通过后再替换 1.3.1。

参考：[Apple File Provider](https://developer.apple.com/documentation/fileprovider/synchronizing-the-file-provider-extension)、[iCloud Drive 下载与保留](https://support.apple.com/en-gb/guide/mac-help/mchl1a02d711/27/mac/27)。Apple 未公开 iCloud 全部内部暂存细节。当前仅阶段 1 源码实施，未发布，不表示迁移已完成。

## 18:58 开发检查点
- 第一阶段 Finder 正常读取与 Pin 专项、双架构 Xcode 已通过；安全副本回收原语的隔离专项通过（dry-run、不同 ETag、活跃 lease、未提交修改及 clean replica）。尚未接入真实旧缓存清理。
- 生产按库 CacheManager 禁止自动 quota 诱发 Finder eviction；设置内去除容量选择和笼统清理按钮，区分内部文件与系统文件，状态栏去除 10GiB 上限。两种 VFS 正常直接上传已确认成功时不创建新永久副本；冲突路径暂保留。待全量回归确认。

## 19:33 上传暂存回收检查点

- 仅系统优先模式，在同步消费者与跨进程 commit 锁下回收已确认的共享内容寻址快照及 WAL 原始 UUID 暂存。要求所有代次已确认且强 ETag、实际文件 SHA-256/大小正确、无待传/失败/冲突/恢复日志、无本地引用及相关活动租约；任何证据不确定则保留。保留历史代次记录，不触碰 Finder 本地文件或远端库。
- 两个同步消费轨空闲时执行，可在后续同步或重启后继续完成；旧版孤儿清扫单独保留，系统优先模式额外检查持久化队列、日志及元数据。
- 上传恢复、共享暂存测试（待传、弱回执、元数据/队列引用、最终回收、幂等性）、原有清理器 28 项、新建接收 250 项及 fork/调度专项已通过。此前 WebDAV 53 项协议、31 项真实隔离服务测试已通过。本轮未跑全量或重新安装。
- 库 UUID 隔离缓存、同步库及 Finder 域；存储连接身份与远端路径用于拒绝重复载入。不同服务器同名库不会串缓存。另发现已建立库切换来源时现有防护显式仅覆盖 WebDAV；其他协议应单独扩展来源不可变保护，尚未修改。

## 19:38 下载与分片专项

- macOS File Provider 实现 NSFileProviderPartialContentFetching，系统决定是否请求整文件或区间；CloudDrive 按系统偏移/长度和对齐要求返回稀疏临时交付文件，每次最多 4 MiB 明文范围。短期内存区间缓存按库 UUID、文件 ID、强版本和区间隔离，不另留完整磁盘副本。系统是否跨应用退出/重启保留已取得范围尚需实际 Finder 验证，不能由协议支持推断。
- scripts/test-webdav-loopback.sh：对 9 MiB+13 字节合成文件验证开头 4096 字节、中间 4096 字节、尾部 13 字节；真实 HTTP 503、传输一半 TCP 断开后仍原 Range/If-Match 重试；拒绝错误 ETag、短片、忽略 Range 的 200、旧版本 412。服务端逐请求记录已核对。
- ./scripts/test.sh --download-only：下载进度 18 项、VFS 默认范围 16 项、版本兼容、同文件互斥/取消/隔离、Finder 状态及缓存证明通过。
- CD_TEST_SANDBOX=1 ./scripts/test-storage-protocols.sh webdav：54 项协议含新增独立 Cryptomator VFS 跨 32 KiB 分块/跳读/EOF/旧版本拒绝，另 31 项实际 WebDAV 服务测试全部通过。
- 以上均为隔离合成数据，未安装新版，未使用实际用户网盘；尚不能等同于新版 Finder 发出 partial callback 的线上端到端实测。

## 19:47 系统优先 build6 本机部署与真实 Finder 测试

- 用户授权重新编译部署测试；1.3.1 build6 主程序/扩展双架构签名通过，已安装至 /Applications。build5 原程序、安装 ZIP、发布 ZIP 保留；凭据、注册表、百度旧数据库的本机加密 SQLite 快照均通过 integrity_check。未重置域；原 demo 在新版启动后继续挂载。
- 独立限速回环 WebDAV（127.0.0.1，2 MiB/s）、CD-QA-Range 两个 32 MiB 合成加密文件。测试 fixture generator: --finder-download-fixture（只允许指定临时路径和隔离测试状态目录）。
- Finder 原生“现在下载”：尚未下载 → 正在下载（可见进度条、取消按钮）→ 已下载；完整文件 SHA-256 与生成样本一致。没有持续逐帧采集百分比，因此实时进度条连续增长仍由用户当前手动确认。
- 第二个文件初始逻辑大小 33,554,432、实际分配 0 字节；pread 跳读 8 MiB+127 / 24 MiB+233 / EOF-17，正确返回 4096/4096/17 字节，分配分别 16,384/32,768/49,152。应用实际审计显示三次 mode=partial size=16384；服务端实际密文 seek 偏移匹配。
- 重新打开文件并读旧区间：服务端 GET 数 4→4，分配仍 49,152；第四次读取以前缺失的 16 MiB 区间，macOS 改用 mode=full size=33554432，最终完整物化，GET 数 4→5。系统完全有权选择全量或分片，不保证跨系统重启始终续传。
- 用户正在手动测试实时进度变化；停止操作 Finder 界面，保留本机 QA 测试服务和挂载，待用户操作完成后再清理 QA（不动实际 demo 库）。

## 19:54 WebDAV 下载进度修复

- macOS 真实慢速探针验证原 async URLSession.download(for:delegate:) 只有完成、没有中间 didWriteData 回调；因此旧实现虽正确下载内容，但 Finder 进度可长期停在起点，完成时才跳满。
- 改为显式 URLSessionDownloadTask + 每任务状态协调器，实际下载字节驱动比例，临时文件仍由系统流式落盘；完成后转移独立临时 URL，保留取消、重试、限流、条件 GET、Range、重定向鉴权隔离及响应长度限制。未验证成功前不报告完成 100%；无总长度不伪造比例；超限错误响应仍保留已知 412/429/5xx 语义。
- 真实限速 TCP 固定长度下载：带 If-Match 19 次、不带条件 20 次中间比例回调，均单调且最终 100%；无总长度不造进度，实际取消保留原文件。分片网络中断恢复、超大 412 错误体、版本校验、54 项 WebDAV 协议、31 项实服、Finder 下载状态专项全通过。
- 用户同意直接重新部署 build7；先保留 build6 原包及加密数据库快照。需在安装后以 Finder 真实限速下载验证前台进度增长。
- 19:56 build7 双架构正式编译、签名、安装及扩展注册通过；build6 可回退，三份加密数据库快照完整性校验通过，demo 原挂载仍存在。在隔离 QA 文件上 Finder 原生“移除下载”回到云端占位，再点击“现在下载”；连续截图观察进度条逐级增加（约 1/6、1/3、1/2、3/4），完成后消失，文件 SHA-256 与生成样本一致。证明不是最后跳满。测试没有操作实际用户文件。

## 20:07 其他标准协议下载能力与系统统一回退

- Finder/File Provider 继续只面对统一 StorageClient/VFS 下载和进度接口；支持真正独立、版本固定的区间读取时才走分片。WebDAV/S3 支持条件 Range（服务端可能忽略），明确返回 HTTP 200 忽略 Range 时转为统一 notSupported，重新完整下载并验证强版本及明文长度；206 响应损坏、版本不匹配、取消、鉴权等错误不冒充不支持。完整回退真实字节进度也会传给 Finder，完成前不报 100%。
- S3 使用与 WebDAV 共用的真实 URLSessionDownloadTask 进度协调器，S3 禁止重定向、每次重试重新签名且保持原 Range/If-Match，实际 TCP 16 次请求验证进度、取消、区间边界、503/断线重试、错误版本/损坏响应、限流。S3 完整 GET 失败仍从头重试，不宣称跨进程断点。
- SMB、NFS 原生 pread 和 FTP、FTPS REST 的受限读均接入同一原语。由于四者没有可移植的远端内容强版本约束，不把 stat/mtime/size 当强校验，也不向 Finder 广告独立随机区间能力。已经掌握完整 SHA-256 的大文件可按 8 MiB 片段下载，临时网络故障只在失败段重试（每段最多两次、每任务额外六次）；REST/区间明确不可用或无内容证明时走完整下载。全文件 SHA-256 验证后才原子交付；混合版本、不完整、取消均丢弃本次暂存并保护原目的文件。临时文件不持久化跨应用重启。
- 隔离验收：SMB/NFS 各六组原生实服专项、FTP/FTPS 各 13 项真实网络专项；共用层九项含失败段重试、强哈希、进度、完整回退、混合版本、取消、清理；四个原生协议均实际沙箱签名 runner 下载 16 MiB+37 字节、SHA 校验、真实中间进度通过。现有下载及 File Provider 区间专项通过，未触碰实际网盘。
- 一键专项：`swift build --product CloudDriveTestsRunner` 后 `.build/debug/CloudDriveTestsRunner --remote-download-resume-only`；`scripts/test-s3-download-loopback.sh .build/debug/CloudDriveTestsRunner`；`scripts/test-ftp-range-loopback.sh`；`python3 Tests/Fixtures/NAS/native_range_probe.py`（先准备对应 bridge 和测试镜像）；`CD_TEST_DOWNLOAD_ONLY=1 CD_TEST_SANDBOX=1 scripts/test-storage-protocols.sh all`。
- 本轮只验证源码与隔离下载专项；未部署、未提交/推送，当前用户使用的 WebDAV build7 不变。其他协议尚未真实 Finder 界面验收，也未保证跨系统重启继续保留区间。

## 20:12 build8 云端浏览与 Finder 状态分离

- 内置浏览器使用专用远端列表接口：每次进入/刷新目录均发出真实远端请求，返回服务器实际条目及远端大小、版本，不叠加尚未上传的本地条目；失败直接显示连接/读取错误，不再静默退回缓存。正常 Finder 枚举合并、持久化队列、冲突和删除保护逻辑均保留。自动文件变化通知不再触发额外的远端目录查询，用户可显式刷新，底栏展示最后一次远端成功时间或失败。
- 移除浏览列表/图标的同步状态、重复活动抽屉、诊断中的本地缓存/离线保留及旧状态、应用内自有 Pin 操作；Finder 管理本地下载和保留。库卡片显示真实挂载/传输状态，不用“运行中”暗示云端可访问，不再扫描 CloudDrive 自有缓存大小作为本地占用。传输列表、活动历史、异常诊断和明确永久删除入口保留。
- online-browser-only：线上列表排除本地待上传项，保留 Finder 待传记录；远端失败不返回本地缓存；原 VFS 枚举 9/9 通过。download-only 通过；前一轮 WebDAV 与 S3 TCP、四协议实服下载专项已通过。未执行不相关的全量回归。
- 已归档 build7 应用与发布 ZIP，三个加密数据库一致性备份通过；已确认活跃传输生产者为 0。正式 build8 打包、签名和安装后另记验证结果。
- 20:14 正式 build8 Release 签名包完成，主程序及扩展均 arm64/x86_64；旧 build7 本机 ZIP、发布 ZIP 和安装 bundle 已归档，官方激活脚本注册成功，三个挂载目录保留。新版运行界面审计显示实际远端目录读取成功（mode=online），此前失败明确记录 FAIL。未改动历史待核验删除或用户数据。

## 20:31 build9 真实传输审计与 Finder 菜单

- 审计历史不删改，默认重点筛选在 SQLite LIMIT 前执行。成功网络完整下载才进入完成历史，缓存命中、分片交付、预览和无法证明的历史读取不计作完整下载；分片实际网络读取单独标明，本地内存命中不发布虚假网络传输。上传入队与远端确认严格区分，旧同步队列也在持久确认后记录一次真实上传完成、执行耗时和结构化失败原因；WAL 同步保留阶段/错误码，禁止因日志重复触发上传。总耗时包括准备、验证和交付，远端读取及解密时间另有字段。
- 真实旧消费轨复制样本一次 PUT、一次上传成功、无下载审计记录，上传恢复专项与十二项日志分类、下载/File Provider 回归通过。应用显示协议、库、阶段、错误原因及状态码；当前任务计数不叠加历史失败。
- Finder 已实际核对：原生“移除下载”和“不同步”存在；第三方库的原生“始终保留”入口未出现，因此保留一组条件互斥的常驻/取消常驻，保留旧缓存安全释放、已排除项恢复及明确确认的永久删除入口；隐藏立即同步、新排除及完整性诊断的重复快捷按钮。签名包菜单声明与真实 Finder 右键选项均已核验。未改变现有保留、排除、删除及回收站语义。
- 20:31 build9 Release arm64/x86_64 签名、原地替换并注册成功，build8 ZIP 和 bundle 可回退，三份加密数据库完整性检查通过，原三个挂载目录仍在。真实界面“重点/上传/下载/诊断/历史异常/全部日志”生效，旧缓存读取未再出现在重点列表，当前失败仅保留真实待核验任务。旧历史缺失的上传回执不伪造。未提交或推送。

## 21:29 标准协议真实上传进度与回归

- 现有 build17 Finder 原生下载/删除/快捷同步切换保持不变。继续完善统一 StorageClient 上传路径：SMB/NFS 从成功的原生 write 返回累计字节，FTP/FTPS 从 libcurl XFERINFO 实际上传字节回调；只作用于当前文件内容传输，不把租约、目录、临时校验或其他事务的字节算进去。
- 远程文件系统协议仍使用库外独立事务目录、临时文件和读回 SHA-256 校验、目标版本比对、原子发布及最终内容证明。发送阶段最高 99%，仅最终核验成功后报告 100%；未知/零长度不虚构进度。保留原生桥接库旧入口 ABI，新增带每任务上下文回调的入口；取消和失败清理语义不变。
- WebDAV/S3 共用 URLSession 上传协调器同样限制发送进度最高 99%，由真正收到成功回执的驱动报告完成。标准 WebDAV/S3 整文件 PUT 没有新增分片上传或持久断点续传；所有协议沿用已有重试、版本保护和失败恢复策略。下载能力仍按驱动能力决定：WebDAV/S3 条件 Range，SMB/NFS/FTP/FTPS 只在完整哈希可验证时安全拼接，否则完整下载。
- 本轮隔离签名 runner 六协议全量 314 项通过、0 失败（WebDAV 51、S3 50、SMB 55、FTP 51、FTPS 53、NFS 52、Registry 2；含真实物理库外事务区检查），额外 WebDAV 实服 31 项全通过。四种原生协议实际上传、下载各 16 MiB+37 字节通过中间进度、完整哈希和最终提交验证。
- 限速 HTTP 实际接收端验证 WebDAV 12 次、S3 13 次中间回调，两个协议的成功和 412 请求都核验完整请求体；条件请求、提交前不足 100%、拒绝时不完成均通过。快速本机网络可能只产生一次中间回调，故快速实服专项不把回调次数当带宽指标；独立限速专项要求多个不同的中间值。
- 一键复测：`CD_TEST_SANDBOX=1 scripts/test-storage-protocols.sh all`；`CD_TEST_SANDBOX=1 CD_TEST_DOWNLOAD_ONLY=1 scripts/test-storage-protocols.sh all`（历史名称，现同时验证真实上传与下载）；`swift build --product CloudDriveTestsRunner` 后 `scripts/test-http-upload-progress-loopback.sh "$(swift build --show-bin-path)/CloudDriveTestsRunner"`。仅使用隔离凭据和测试库；尚未安装或推送新改动。
- 21:30 最终组合专项全部六协议通过，退出码 0；WebDAV/S3 实际分段能力正常，FTP/FTPS/SMB/NFS 实际上传分别 287/254/254/254 次中间回调。现装应用版本仍为 build17，未改正式库。

## build18 六协议抽象层能力与正式验收

- 新增可向抽象层查询的独立随机访问（兼容既有 supportsResumableDownload）与完整文件强哈希验证分段能力，后者只有实现并授权原生偏移读取的协议适配器启用。旧版序列化能力缺少新字段时仍安全解码。访达及加密格式共享能力判断，不向 Finder 虚报四种仅能完整验证的原生协议为独立随机读。
- 六协议独立加密库实际跨 32 KiB 加密块、错序跳读、EOF 与陈旧版本拒绝均通过；WebDAV/S3 是条件网络 Range，SMB/NFS/FTP/FTPS 是完整验证快照回退。六协议 16 MiB+37 的确定性非均匀大文件上传/下载/错序随机读 12 项全通过。完整协议回归 319/319，额外 WebDAV 实服 31/31。
- 单独实际 TCP/原生实服故障注入：WebDAV/S3 区间重试、服务器忽略 Range、版本变化/响应损坏；FTP/FTPS REST 和中断；SMB/NFS 偏移、并发变化、取消和断线；共同层仅重试失败段、缺证明回退全下、混合版本拒绝、缓存安全失败关闭；Finder 下载和范围专项，全通过。
- 所有标准驱动当前支持可靠整文件上传及实际发送进度，不宣称持久断点上传或 S3 multipart（尚未实现）。一键验收脚本 `scripts/test-transfer-contract.sh`，输出独立报告。保留现装 build17，正式构建 build18。
- 21:40 Release build18 主程序、File Provider、Quick Action 三者版本一致，arm64/x86_64 均存在且签名 Team 一致；两架构原生 SMB/NFS 桥接库均导出真实上传字节回调。ZIP 完整性检查通过。以实际发布包桥接二进制复跑六协议 12 项大文件传输与错序范围专项，全部通过。复测命令：`CD_TEST_RELEASE_APP="$PWD/build/dist/CloudDrive.app" CD_TEST_SANDBOX=1 CD_TEST_DOWNLOAD_ONLY=1 scripts/test-storage-protocols.sh all`。
- 21:41 队列空闲后原地安装 build18，保留 build17 发行 ZIP、旧应用及三份加密数据库一致性快照，两个扩展注册正常，原三个挂载仍存在。真实 Finder 的原生“移除下载”“移到废纸篓”及快速操作内同步切换菜单正确。对隔离 32 MiB 合成文件移除下载后实际分配为 0；系统随机读 8 MiB+127、24 MiB+233、末尾17字节，全部与原始文件一致，实际分配依次 16/32/48 KiB；服务端密文区间请求日志匹配。未操作真实网盘文件，未提交或推送。

## 21:50 build18 驱动层并发与恢复追加验收

- 使用正式发布包中的 native 桥接二进制、隔离签名 runner 和六种临时实服，WebDAV/S3/SMB/NFS/FTP/FTPS 每种三轮共享同一客户端实例四路并发，18/18 轮通过。合计 72 个不同非均匀文件（各 2–5 MiB），72 次并发上传、72 次并发下载、72 次随机区间读、72 次陈旧版本下载拒绝并验证已有目标未被覆盖、72 次条件清理和文件不存在确认。每任务独立强版本、实际进度单调/仅完成时满格、完整文件及区间字节均一致。此测试验证并发正确性，不宣称原生写操作绕过安全租约并行提交。
- 追加 release-hardening-only 全部通过（协议安全、响应和路径边界等）；upload-recovery-only 全部通过，含同步数据库 schema 53 项、WAL 崩溃恢复 37 项、入队/确认原子性及响应丢失时不盲目再次 PUT。测试故障日志为主动注入的异常，退出码均为 0。
- 新增一键独立压力模式 `CD_TEST_RELEASE_APP="$PWD/build/dist/CloudDrive.app" CD_TEST_SANDBOX=1 CD_TEST_STRESS_ONLY=1 scripts/test-storage-protocols.sh all`，亦纳入 `scripts/test-transfer-contract.sh`。仅增加测试与记录，不修改正式驱动实现，不覆盖已安装 build18。

## build19 正式应用真实建库发现的缺口（22:11）

- 六个仅在回环地址的临时标准协议服务中，正式 build18 UI 实际建立、保存并挂载了 WebDAV、S3、SMB、FTP、NFS 五库。S3 连接正常但默认根前缀 "/" 建库会生成错误 /bucket//object；核对实际服务器 HEAD 请求后修复归一化，S3 默认根前缀真服务回归 54 项通过。
- 四个挂载在真实 Finder 创建嵌套目录、零字节文件及非均匀普通文件时，首个远端上传确实成功并留下持久完成回执，但本地 sync_items 的未登记父目录被重新绑定，违反自引用外键，后续队列阻塞。保留确认回执及待上传内容，不盲目重试远端写入。新测试独立重现 SQLite 19 FOREIGN KEY，按接受阶段现有规范在确认阶段仅绑定已有父目录镜像；VFS 仍持有真实层级，不合成假父行。创建接受完整专项（250 项）与真实形态的嵌套回执关闭、幂等重放均通过。
- NFS 应用内建库与远端目录读取成功，但实际 Finder 操作阻塞。采样 libnfs 在 sandbox 内反复探测保留端口；macOS 非 root 客户端改用系统临时源端口，EPERM/EACCES 停止试探。服务端如果要求保留源端口则保持拒绝，不提权。官方固定源归档、补丁和许可证打包，NFS 隔离签名进程16 MiB上传、下载、随机范围通过。
- FTPS 系统授权的测试证书只在用户域 SSL/127.0.0.1 有临时信任，Security 校验证书成功，但系统 libcurl 仍拒绝；该精确信任及证书已撤销。连接专属 public PEM 证书配置和真实 FTPS 测试共 61 项通过（含错误主机名、未受信与无效证书拒绝），不改系统信任或取消 TLS 校验。用户最新要求暂时忽略 FTPS 实机建库，只继续其余五协议。
- 当前修复正式构建 build19；实际五个库的同步和读写需部署后再次验证。废纸篓机制保持原样，不添加伪可恢复删除。

### Build 20 — stale directory listing and upload receipt isolation

A live FTP duplicate and concurrent nested-create acceptance exposed a confirmed upload receipt whose local identity could not be resolved. Its pending receipt blocked subsequent create requests with Finder -1005. The directory refresh now captures an absence baseline before network I/O, rechecks stable identity, persisted metadata, descendant changes, and both pending operation tracks under the commit lease before removing local rows, and presents retained local items to Finder. An exact confirmed upload receipt with an unknown/retired identity remains quarantined for recovery, retaining its payload and gating both queue tracks; unrelated objects may proceed. No remote write is repeated to resolve this local failure. Deterministic direct/encrypted listing and journal regressions passed; on-device retest is required before claiming the original receipt recovered.

### Build 22 — version-bound Cryptomator directory entry moves

Directory moves retain the directory's own UUID and do not traverse or relocate its ciphertext content directory. The common format layer checks the pinned dir.c9r identity, prevents cycles and target overwrite, prepares a new long-name record when required, conditionally moves the pointer, verifies both ends, then safely removes only the old wrapper. WebDAV uses an external staged empty-shell check; native drivers use nonrecursive rmdir; S3 reserves a source-scoped conditional transaction outside the vault before creating the target, and completes only a matching interrupted plan. The local source row stays protected until confirmation. New dirid.c9r backups now store the directory's own ID as the official Cryptomator DirectoryIdBackup implementation does; existing backups are not blindly overwritten. Dedicated five-protocol independent-reader checks verify short/long name round-trip, child ciphertext versions, directory ID, collision/cycle refusal and decrypted bytes. Installation requires successful final protocol and Finder acceptance.
