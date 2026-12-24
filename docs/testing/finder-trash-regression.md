# Finder 原生废纸篓专项回归

仅使用独立 CD-Live-WebDAV 合成库及新创建的小样本。核心与原生 Finder 是两个独立验收门槛；不使用真实用户文件，也不清倒全局废纸篓。修改什么测什么，未经明确要求不跑全量。

## 自动专项入口

- `./scripts/test.sh --suite VaultSystemArea,ContentRevision,FinderMetadataRouting,FileProviderPresentation,MinimalNativePreview`：管理区、版本、回调路由与展示的相关专项，不跑全量。
- `./scripts/test-vault-system-area-webdav.sh`：全新的回环 WebDAV + 独立故障代理，启用文件槽及目录 MOVE；测试真实加密布局、入场/恢复/递归清理、标记碰撞、同设备重新解锁、重复回调、恢复目标冲突、网络 503、已接受上传等待及版本代次。仅运行 VaultSystemArea,ContentRevision。已编译 runner 时可显式使用 --no-build；仍必须独立环境。结束自动停止本次两个监听器并保留证据路径。
- `python3 scripts/verify-finder-trash-matrix.py <evidence-directory>`：只读验证 Finder 实机证据，不能代替 UI 实测。支持 --roots 和 --entries 记录单项/小范围复测。可用 --through undo 验证恢复阶段，此模式明确不算永久删除通过。
- `python3 scripts/capture-finder-trash-states.py --phase before|trash|undo --parent <test-directory> <explicit-relative-sample-paths...>`：只读采集明确命名的隔离 CD-Live-WebDAV 合成项，输出与验证器兼容的 JSON，不读取内容、不调用下载、不自动执行 Finder。

## 真实 Finder 操作及证据

1. 对隔离库原始 d/ 目录使用 inspect-cryptomator-fixture.py 保存 matrix-baseline.json。通过 Finder 粘贴小合成样本，待全部已上传，保存 matrix-upload.json。
2. 准备 3 个文件（仅云端、已下载、保留下载）及 4 个三层目录（全云端、已下载、保留下载、内部混合）。文件仅云端以 stat dataless + 0 blocks 和 File Provider 下载状态交叉确认；其他文件已下载且有块。保留状态同时以真实 Finder 原生徽标确认，子文件继承。典型共 7 顶层/27 对象。
3. 清点目标稳定标识、真实 parentItemIdentifier、isUploaded、isDownloaded、POSIX 模式、BSD flags、blocks，写 matrix-before-states-final.json。键为相对顶层目录路径，值为 stat、stable、parent、uploaded、downloaded，stat 来自 `stat -f '%Sp %Sf %b'`，版本字段保留 fileproviderctl evaluate 的原样。勿通过读取数据来确认 cloud-only。
4. Finder 选择仅合成样本并 Command-Delete。逐项在 File Provider .Trash 下检查同一身份、顶层父为 NSFileProviderTrashContainerItemIdentifier、嵌套父不变。待回调和云端事务确认（非乐观路径），捕获 matrix-trash-states.json（stat/id/parent/upload/download）以及 matrix-trash.json（原入口密文各搬移一次、新增各一个恢复记录、子项密文不变）。
5. 核对 Finder 编辑菜单撤销对象数，Command-Z。等待枚举及权限刷新完成，捕获 matrix-undo-states.json、matrix-undo.json。稳定ID、父、下载状态、正常写权限均与原状态一致；云端密文应逐字节恢复。若某一项有 uchg 或不可写，禁止把仅身份恢复计作权限完全通过。
6. 再次执行混选移入，仅选择全部合成样本并发起立即删除；现场确认后执行。核对原目录/废纸篓无样本、matrix-purge-final.json 与原始 matrix-baseline.json 物理清单完全一致。验证器必须通过。保留项目的删除不等于驱逐本地内容，避免误改保留策略。
7. 断网、上传中、重启分别记账。核心 loopback 故障注入不能标为真实 Finder 断网通过。实际上传中必须先观察 isUploaded=0、isUploading=1，再发起移入；确认既有上传结算、真实密文移入、无重复上传或丢失；网络超时必须保留原对象并返回可重试错误。真正未同步且明确排除的本地内容不能为移入废纸篓被偷偷上传。

## 验收不变量

- Finder 本地数据由系统管理；app staging、内部 cloudOnly 同步状态、实际 Finder 下载状态分别观察，不能混为一个字段。
- 仅为经实际稳定身份和准确加密管理区记录验证的对象提供回收权限；普通 UI 或新建不能访问管理区。
- 失败不得降级成永久删除、擅自覆盖同名数据或生成重复记录。单写设备假设下仍需持久记录和明确已接受操作恢复。
- 物理库存证仅有 test vault 的密文路径、SHA256 与尺寸，不保存真实库或密钥。测试清理后 187 原对象 + 11 管理区对象仍为真实夹具当前基线。

当前版本证据见 vault-system-area-trash-design.md。已完成七项移入/撤销/重复/永久清理的数据验收，历史捕获的单个深层目录权限滞后由严格验证器发现，不跳过此检查。2026-12-24 13:27 使用最新安装版复测三层目录 5 个对象，全部可写、无 uchg，稳定 ID、父目录、下载状态及 207 项密文全部一致；通过移入/撤销检查。现场确认后完成永久删除，验证器完整 PASS（1 顶层 / 5 对象、207 密文恢复、199 基线密文完全一致）。

同日上传中场景：实际 Finder 上传未结算时移入废纸篓、重连并重启修复版后自动消除版本冲突；系统原生撤销后保留同一稳定 ID、恢复原父目录，199 项密文完全等同于上传完成基线，文件 0 blocks 且 isDownloaded=0，无额外下载。现场确认后再次移入并永久删除，原始 198 项密文路径、大小、SHA256 全部恢复，两个样本均无残留；故障注入 WebDAV 自动专项已通过，但尚不等于全部真实 Finder 断网/重启矩阵。

## 独立离线实机证据（2026-12-24）

- `python3 scripts/verify-finder-trash-offline.py <evidence-directory> --through undo`：实际 Finder 离线移入、离线撤销、重连恢复阶段核验；不带 --through undo 还会要求 purge-final.json 等于测试前基线。
- 使用确认已上传的小样本 CD-TRASH-OFFLINE-1224.txt（35 bytes），仅临时暂停独立回环合成 WebDAV 监听器，两个45秒 watchdog 均自动恢复。第一次离线移入时云端199项完全不变；恢复后原入口密文搬至回收管理区，另添1记录，原198项不变。第二次离线撤销时200项密文保持，重连后199项完整回到上传基线。实际 Finder 原稳定 ID、父目录、下载状态和权限一致，上传结算。专项核验 PASS through Undo；13:38 用户确认仅清理该合成文件，实际 Finder 永久删除，完整离线验证器 PASS，最终 198 项密文完全一致、原目录及废纸篓均无样本，服务正常。
- 证据为 .build/finder-trash-1224/offline-retest/ 下的 baseline.json、upload.json、before-states.json、during-offline.json、after-reconnect.json、trash-states.json、during-offline-undo.json、after-undo-reconnect.json、undo-states.json、purge-final.json。物理快照采集时另核实测试服务处于停止态；比较器不自行推断断网。

## 正式发布候选（阶段提交，尚未开启）

- 2026-12-24 合入 `7c61e9e2` 的六协议冷目录删除修复；`CLOUDDRIVE_BUILD_PRODUCTION_VAULT_TRASH` 为独立 Release 编译门控，默认关闭。普通版本不因新增代码而扩大正式库的恢复废纸篓行为。
- 文件槽位持久时间线、目录持久移动及恢复废纸篓必须在同一经过资格验证的加密库上下文中共同启用。旧版已经接纳的永久删除继续按持久收据恢复，不改写为新的恢复记录。
- 策略脚本已验证独立编译条件、测试 UUID、普通 UUID、无效 UUID 及运行时变量不能开启未编译能力。完整核心和真实六协议全量门禁正在执行，阶段提交不宣称正式已上线。
- 正式能力需逐协议验证新恢复废纸篓路径（不是沿用旧永久删除通过数据），保留 NAS 协作命名空间、FTP/TLS、NFS 版本等真实能力资格；其他协议目前不得凭名称自动开放。
- 应用内测试写操作、模拟密钥、测试数据库仍属于隔离机制，不纳入正式 Finder 功能。
