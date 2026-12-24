# Finder 六协议自动验收运行手册

本次 build 37 的 216/216 场景均在真实安装应用和六个隔离挂载上执行，详见 [覆盖测试报告](../archive/acceptance/build37-six-protocol-finder-coverage.md)。把本次可靠工作流固定下来，不再每次临时编写访达操作。

## 日常与发布的构建前置标准（2026-12-24）

日常优先 Xcode 本机增量编译/Run，确认当前签名主程序、扩展及隔离域真实加载后即运行受影响专项，两类自动验收入口均无需分发 ZIP。只有正式发布或用户明确要求全量才运行全量；发布才生成双架构签名包。详见 [Xcode 实时开发与 Finder 测试标准](../development/xcode-live-development-and-finder-testing.md)。不要为测试重复卸载、重建域或关闭 macOS 安全检查。

## 两类一键验收，不混淆

1. **无人值守真实挂载矩阵**：`scripts/run-finder-operation-matrix.py`。从新样本准备到新增、修改、复制、改名、移动、删除、云端核验全自动。操作真实 File Provider 本地挂载，并不是单元测试；但不冒充 Mac 原生 Finder 界面手势。适合高频回归，不依赖手动选中或剪贴板。
2. **原生 Finder UI 验收**：`scripts/finder-native-cua-workflow.js`，由已授权的 CUA 原生应用控制会话加载，提供可重复使用的 `start()`、`prepare(phase,groupIndex,verifiedPredecessor)` 和 `commit(observationConfirmed)`。每组操作使用相同的真实受理路径。外部控制器按阶段自动准备、核验界面、另一次调用提交、再核验云端。单项改名需要检查内联名称截图；系统权限弹窗、锁屏、目标不符时停住，不绕过。不能从普通 Bash/Node 直接调用 CUA 私有会话，也不应把无人值守挂载回归冒充原生粘贴板测试。

## 开始前

- 使用 **明确的合成保险库**（CloudDrive-CD-Live-{WebDAV,S3,FTP,FTPS,SMB,NFS} 或 -MBP 后缀）。从已挂载目录读取 `com.apple.file-provider-domain-id` 并核对真实 UUID，不能仅看目录名。正式库绝不参加。
- 每一轮唯一 `CD-operation-matrix-*` 运行名，独立日志与样本清单，禁止覆盖已有样本。远程验证数据路径必须是同名隔离保险库。Docker 只读快照仅限打有测试标签的容器。
- 保留上一版应用以及所有未结算队列，确认没有用户真实活跃传输；签名、架构、扩展版本和隔离库预览范围核对后才安装候选版。
- 先跑全量核心、协议、故障与传输压力测试，再运行真实挂载/原生操作矩阵。

## 无人值守运行命令

```bash
python3 scripts/run-finder-operation-matrix.py \
  --mount CloudDrive-CD-Live-S3-MBP \
  --domain-id '<已验证测试库 UUID>' \
  --run "CD-operation-matrix-auto-$(date +%Y%m%d-%H%M%S)" \
  --evidence-dir ".build/auto-matrix-$(date +%Y%m%d-%H%M%S)/S3" \
  --cipher-root '<S3 隔离服务器上的实际物理保险库路径>' \
  --allow-write
```

SMB/NFS 的独立 Docker 测试服务用 `--container <明确测试容器名>` 替代 `--cipher-root`，从固定隔离路径只读复制密文。禁止在正式库执行。六个协议分开运行，可在没有共享冲突时并发进行；失败自动停止后继阶段，保留全部尝试结果。下一次用新的唯一运行，禁止在结果不明时盲目重做。

## 原生 Finder 自动操作顺序

1. 通过 Python 的 `test-finder-operation-matrix.py prepare` 准备样本和本地源文件。核验 `scaffold.json` 通过。
2. 在授权 CUA 会话选择 Finder 并加载 `finder-native-cua-workflow.js`，建立独立窗口。配置必须来自已核验 manifest：`mount`、`run`、`verifiedDomain`、真实 `cloudStorage`、独立 `localSource`。例如创建工作流后调用 `await workflow.start()`。
3. 对每个阶段和六组对象分别运行两次调用：`await workflow.prepare("added", 0, true)`，查看严格匹配的选中项及必要截图；再 `await workflow.commit(true)`。按 0..5 顺序推进；不要把准备与提交压成无法核对的连续键盘宏。
4. 新增：目标标签页先导航至空合成目录，另一个标签页导航到本地源。复制：Cmd+C，回到父目录、打开精确空目标，Cmd+V。移动：Cmd+C，目标空确认后 Option+Cmd+V。删除：仅选择 `MatrixCopy` 中已有独立身份的副本，Cmd+Delete，不动 `MatrixMoved` 原件。
5. 重要经验：从 Cmd+C 到粘贴之间不输入路径、不调用 paste(text)、不更改系统剪贴板。先确认源选择真实生效，再确认目标已经切换且为空，才提交。发现 textClipping、上一组选中项或 UI 状态旧值时立刻保留证据、核对真实源 SHA，仅清理明确的合成误粘贴对象。**UI 显示不算通过；先看远端。** 界面未响应不自动重发移动或删除。
6. 内容修改使用实际挂载文件写入（`test-finder-operation-matrix.py edit`），保留同一稳定身份、校验原始内容；原生操作由 CUA 完成。批量改名预设为添加文本 `Renamed-`、名称之前；确认示例和选中数量，单文件内联编辑检查截图后提交。
7. 每处理完六组，调用 verifier 的相应阶段 (`added`, `modified`, `copied`, `renamed`, `moved`, `deleted`)，带 `--prior` 上一成功阶段和 `--cipher-root` 实际服务器密文。只读核验。通过后才进入下一个阶段。复制前后还应验证原件与副本独立身份和实际解密；目录移动只迁移加密入口，不传输子树。
8. 真实远端和 Finder 树、SHA-256、稳定身份、物理对象差异等全部通过后，生成 `python3 scripts/report-finder-operation-coverage.py <六协议证据总目录>`。必须返回 216/216 且退出 0；不得静默跳过未执行阶段。应用的活动传输和当前异常也要确认清零。

## 自动恢复/阻塞

- 所有步骤保留原始执行证据，不重发已发出但结果不明的写操作。证据不足持续待核验，不能靠清理队列制造成功。
- 组件测试/协议测试能够在没有图形界面的情况下执行；真正原生 Finder 界面，需要已登录并授权的 Mac 图形会话。锁屏、断开屏幕控制或许可弹窗导致不可用时保留阶段，恢复后先读实际状态，不模拟通过。
- 这次已实际使用上述 CUA 原生交互顺序完成 build 37 216 项覆盖。独立脚本提供未来可复用的同序动作和验证入口。自动运行挂载矩阵不声称验证原生拖放手势、中间每一瞬间的锁定或任意跨设备并发。


## 原生小样本快速验收（build 43 新增）

`test-finder-native-smoke.py` 作为完整216场景之外的独立原生手势验收，可在任一已经核对确切域 UUID 的 CD-Live 标准协议测试库执行。只用唯一运行目录，保证与同库完整矩阵不同时写入。示例（NFS 测试容器、域 UUID 由授权环境实际核对；其他协议可用 `--cipher-root`）：

```bash
args=(--mount CloudDrive-CD-Live-NFS-MBP --domain-id "$VERIFIED_TEST_DOMAIN" \
  --run "CD-operation-matrix-gui-$(date +%Y%m%d-%H%M%S)" \
  --evidence-dir "$PWD/.build/native-smoke-$(date +%Y%m%d-%H%M%S)" \
  --container "$VERIFIED_TEST_CONTAINER")
python3 scripts/test-finder-native-smoke.py prepare "${args[@]}" --allow-write
python3 scripts/test-finder-native-smoke.py baseline "${args[@]}"
```

先等待 baseline 成功，再打开合成目录的 Origin：确认仅有 a.bin 与 Tree，选中两项 Cmd+C，回父级打开空 CopyBox，Cmd+V。核验 `copied`；同样从 Origin 选择原件，打开空 MoveBox，Option+Cmd+V，核验 `moved`。从真实 CopyBox 仅选两件独立副本 Cmd+Delete，核验 `deleted`。到 MoveBox 右键 a.bin → 移除下载，先确认 `evicted`（没有读取已逐出的文件）；再右键「现在下载」，核验 `cold-read`（先查本地分配块，再读 hash）。例如：

```bash
python3 scripts/test-finder-native-smoke.py copied "${args[@]}"
# 按以上真实 Finder 动作依次执行 moved / deleted / evicted / cold-read。
```

每个阶段失败可以只重跑对应只读核验，**禁止自动重发 GUI 写入操作**。成功证明使用独立身份、内容 SHA-256、完整远端物理清单、准确新增/移除数和移动密文原字节。每次观察留存唯一 attempt 目录。纯回归：

```bash
PYTHONDONTWRITEBYTECODE=1 python3 scripts/test-finder-native-smoke-regression.py
```

该脚本 14 项纯校验已接入 core gate；不需要 AI、真实网络或屏幕权限。实际原生 Finder 手势仍需已登录可操作的桌面，可由用户或授权 CUA 完成。build 43 的 NFS 原生验收六阶段已真实通过，详见 [完整报告](../archive/acceptance/build43-six-protocol-cold-directory-acceptance.md)。
