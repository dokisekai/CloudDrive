# CD-Live 五协议只读一致性实测（2026-12-23 00:33 CST）

范围：仅 WebDAV、SMB、FTP、NFS、S3 独立测试库；基于已导出的 VFS 目录/文件、元数据、mirror、queue、WAL 只读快照，直接读取隔离后端的加密对象，使用 Finder `fileproviderctl evaluate` 读取状态。未读取正式用户库，未打开 Finder 文件正文，未执行下载、上传、重试、删除或数据库修改。FTPS 未包含于本次五库授权范围。

## 实测结果

|协议|DB目录(含根)|DB文件|已证实目录标记|密文大小匹配|已比对证据哈希|无可比哈希|Finder非排除/上传确认|排除|
|---|---:|---:|---:|---:|---:|---:|---:|---:|
|FTP|89|74|73|61|60|1|134/132|28|
|NFS|58|38|54|37|37|0|92/91|3|
|S3|86|64|70|51|51|0|121/120|28|
|SMB|59|37|55|37|37|0|92/91|3|
|WebDAV|59|37|55|37|0|37|92/91|3|
|总计|351|250|307|223|185|38|531/525|65|

601 个 DB 条目包括 5 个根。65 个 `localOnly` 条目均对应 Finder 排除状态，非错误。父目录引用与链路、稳定标识、名称与路径在本地 DB 内未发现额外冲突；NFS 一处 mirror 父 ID 缺失属于下述已知历史任务。目录加密标记 `dir.c9r` 的内容应匹配逻辑目录 ID，不是 Finder stable alias；实际 NFS 存在合法 `fp_UUID` 别名，已按不同标识空间正确核对。历史已删除 mirror 记录 150 个，不当作现存文件。

185 个可比已保存证据均匹配，FTP/SMB/NFS 使用保存的 `sha256-...` 内容标识，S3 本次 rclone fixture 使用其单对象 MD5 样式 ETag；不是所有 S3 ETag 都可当 MD5。WebDAV 37 个仅有不透明 ETag，FTP 已知历史空文件 1 个无可信保存版本；不能把“大小正确”当成内容一致。未发现未索引的云端 `.c9r` 条目；双采样物理密文对象均无变化。**不是全部状态一致**，下述问题需分别处理。

### 已知历史自动上传回执任务（2个，不重复算新增故障）

1. FTP `实机测试/空文件_副本.txt`：快照 queue 存在、WAL committed，mirror localCommitted，远端物理对象存在且 68 B 密文符合空文件格式，Finder 已上传确认。这里是待恢复的历史回执残留，不应盲目重复发送；无可比保存哈希，不应强行承诺内容证据。
2. NFS `多选验收-224643/甲文件/源/文件1.bin`：快照 pendingUpload，WAL committed，mirror localCommitted 且父 ID 空；远端目标物理对象不存在，Finder `isUploaded=0, isUploading=0`，本地已下载 50000 字节。必须保留待上传内容、先由现有恢复链路验证，不能因 WAL committed 就宣告远端成功。

### 额外历史重命名问题（5个独立操作）

- FTP、SMB、S3、WebDAV 各一份 `实机测试/上传样本.bin`：VFS/DB/物理密文仍为旧名称，Finder 显示 `重命名样本.bin`。同一个稳定 ID，Finder 实际 `isUploaded=0` 且 `NSFileProviderErrorDomain Code=-2009`。
- FTP `多选验收-224643/丙混合/规范复制-2302/混合目录`：Finder 当前为 `已改名-混合目录`，稳定 ID 完全相同，父 ID 一致，Finder `isUploaded=0`、-2009，密文标记仍在旧名字路径。其4个目录/文件后代自身都成功上传并按稳定 ID 正确识别；仅因祖先显示名变化导致路径差异，不应当成4个独立传输失败。

这些是历史未同步的重命名表现，不是新建重复文件，不代表内容损坏，也不能断言远端接受重命名。应在两文件自动恢复主线完成后，独立分析 rename callback 参数、保存的旧版本/新名称、并发变更与 ETag 检查，按现有安全事务流程修复；扫描本身只提示，不应自动改名/重试/删除。

## 可复用只读工具

`scripts/scan-live-fixture-consistency.py`（仅 CD-Live fixture，输入快照显式提供；默认不触碰 Finder，`--finder` 才读取系统状态）：

```sh
python3 scripts/scan-live-fixture-consistency.py \
  --inventory /tmp/clouddrive-live-inventory-20261223.json \
  --fixture-root /tmp/clouddrive-live-six.EXAMPLE \
  --smb-container clouddrive-live-smb-53496 \
  --nfs-container clouddrive-live-nfs-53497 --finder > report.json
```

快照 JSON schema：每协议 `dirs` 为 `[id,name,parentID,remotePath,stableID]`，`files` 为 `[id,name,parentID,remotePath,cleartextSize,stableID]`，`meta` 为 `[id,name,parentID,remotePath,status,remoteETag,localETag,size]`，`mirror` 为 `[id,name,parentID,remotePath,status,etag,size]`；queue/WAL 首列逻辑 ID，余列仅显示诊断。此次原始诊断存档 `.build/diagnostics/live-consistency-20261223-0033.json`。

## 正式扫描的后续方案与局限

- 本次测试直接检查 fixture 的物理文件与密文哈希，**不等于真实远端通过各协议 API 的在线验证**；正式工具应从统一 StorageClient 的 metadata/list/read 只读接口取得远端证据，不绕开实际鉴权或协议。对没有强内容标识的远端显示“内容未验证”，可另行明确授权逐项密文读取校验。不可拿 Finder 下载状态或本地缓存冒充远端证据。
- 快照来源并非一次跨数据库原子事务，Finder 正常活动可变化。已双采样物理对象并比较快照文件时间，扫描期间物理对象未变化；无法证明整个系统静止。正式实现为每个 vault 记录快照版本和任务代次，结束时重采 DB 版本和活跃任务，跨代/变化对象单列待复核。read-only SQLite 连接应用 snapshot transaction，避免直接写入或改队列。
- 正式逻辑需要处理长名称 `.c9s`（当前五库均 `.c9r`）、目录 `dirid.c9r` 及合法空桶、非 Cryptomator 映射库；本次仅 8 格式短名称 fixture，忽略 `dirid.c9r` 辅助标记，未做加密名称逆解、明文逐文件下载或 EOF 稀疏内容验证。额外云端条目只列出，不删除。
- 以库 UUID、逻辑 ID、稳定 Finder ID 分开索引；父 ID 映射需先解析合法 alias。路径缺失时先按稳定 ID 寻找同父目录现存名称，祖先改名仅计一次故障。对 Finder `excluded`、明确本地修改/未上传/冲突分开分类；旧任务和已验证回执残留归类历史，不报作未知问题。操作风险需显式阻断：禁止 scanner 自动修复、重复上传、删除或重置 Finder 域。
- 复用现有一致性检查的界面与调度，而不是另造另一套传输流程。建议输出每库统计、差异清单、稳定 ID/父 ID、证据强弱、内容状态、时间、最后一次任务和建议处理动作；先给只读预检结果，经用户授权才走原有修复/恢复入口。对未验证哈希、协议不可用、被排除项和扫描中变化显示区别，避免误导为同步成功。
