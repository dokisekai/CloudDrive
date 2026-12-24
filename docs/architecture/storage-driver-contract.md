# 统一存储驱动合同（当前版本）

## 架构边界

上层 Finder、同步、持久队列、VFS 和 Cryptomator 格式只依赖 `StorageClient`、能力标记与明确的资格校验。驱动实现认证、路径、底层增删改查、传输以及能证明的版本/条件能力。加密库规则由统一加密库操作层负责。

- WebDAV：HTTP DAV 条件操作、范围读取、MOVE/COPY 结果验证。
- S3：对象存储、签名 Range、条件能力；不能把模拟移动当成本地原子重命名。
- SMB2/3：libsmb2 C 桥用户态直连，不要求 Finder 预先挂载共享目录。
- FTP/显式 FTPS：libcurl，FTPS 验证 TLS 证书且拒绝静默降级。
- NFSv3：libnfs C 桥用户态直连；不是系统 NFS 挂载或普通本地目录冒充 NFS。
- Dropbox/Google Drive：各自官方 SDK、明确授权、限流和真实能力；未通过完整写入资格的状态不自动放开。OneDrive 前端尚隐藏；历史百度直连继续停用。

## 操作与安全合同

1. 连接、账号、vault ID 与路径隔离，不按别名猜测身份。不存在、权限/认证失败、网络错误和结果不确定必须不同处理。
2. 创建不覆盖同名未知数据；条件更新、删除和移动必须按底层支持能力与明确前置校验。上传需完整内容/回执证明，禁止把半成品当已成功。
3. 目录递归删除需独立核验加密目录指针、成员、精确路径及适用的版本。未知成员或不确定结果时不得继续破坏性操作；不是每个服务器都支持原子删除。
4. 单写和协作命名空间可使用明确的事务及租约机制，遗留未知锁不能盲目清除；不保证与任意第三方写入者的 CAS。
5. 读操作只有在强版本与范围结果均可证明时才能独立返回随机字节；否则采用已验证整对象读取/组装，不无声混合版本。
6. 传输并发上限由应用配置共享，实际并发受驱动和服务端限制；本地文件驻留状态由 Finder 管理。
7. 明确区分已接受本地事务、已确认云端操作、待重试和最终异常，持久队列不得假报成功。

详见 [协议矩阵](storage-matrix.md)、[加密库操作层](encrypted-vault-operation-layer.md)、[同步规格](sync-specification.md) 与 [最新测试](../testing/v0.2.0-build50-validation.md)。

## 测试

- 针对单一协议：`scripts/test-storage-protocols.sh smb`（也支持 webdav、s3、ftp、ftps、nfs）。
- 独立传输合同：`scripts/test-transfer-contract.sh`。
- 普通目录直连：`scripts/test-direct-mapping.sh all`。
- 正式自动化门禁：`scripts/test-reliability-gates.sh all`。实际 Finder 与签名包验收独立进行，参阅 [测试索引](../testing/README.md)。
- 所有测试只使用专门的合成服务器、临时账户与目录。真实生产库、正式账号无权被测试脚本清理。

## 历史设计与验收
此前系统挂载候选、阶段性未启用的协议、不同 build 的矩阵和详细设计演进保留在 [历史协议合同记录](../archive/decisions/storage-driver-contract-history-2026-12.md)。这些不是当前能力声明。
