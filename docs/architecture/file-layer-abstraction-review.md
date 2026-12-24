# 文件层抽象核对（明文与加密平行）

## 目标

```
Finder / FileProvider + 应用只读查看、状态展示
           |
  稳定身份、缓存/快照、持久事务队列、版本/路径校验
           |
       VFSProvider / SyncVaultAccess
         /                      \
 DirectMappingVFSProvider     EncryptedVFSProvider
 普通路径、原始字节           Cryptomator 格式 7/8
         \                      /
                 StorageClient
       WebDAV / S3 / SMB / FTP / FTPS / NFS
```

前置的协议资格、数据安全、取消/失败恢复、身份状态、按需下载和后置的协议传输都应共用。底层加密名称/目录指针、长名包装、内容认证及加密库管理区的物理语义只属于加密实现。明文路径必须受所选远端根约束。

## 当前代码实际情况

- 已共用 File Provider、`VirtualFileSystem` 门面、`VFSProvider` 的 list/read/write/move/copy/delete 接口、`SyncManager` / `SyncService`、数据库身份/别名、目录展示缓存、操作日志以及 `StorageClient` 六协议驱动；无须创建额外的协议堆栈。
- **尚未完全达到仅在一层分流的目标。** `VirtualFileSystem+Operations`、File Provider create/modify/reparent/delete 和 SyncService replay/execute 仍有 isEncrypted 分支。原因不全是加密本身：生产目录移动、文件槽位时间线和加密库废纸篓的资格目前依赖 qualifiedEncryptedStorage；普通文件路径已使用基础队列、版本和身份保护，但不能据此声称两个模式的事务路径完全相同。
- 文件数据路由可继续抽象成 VFSProvider 的明确能力和事务计划（如前序依赖、源/目标凭证、发布/取消、目录变更证明和终态发布），由两个提供者各自生成与验证物理计划。共享队列只处理身份、代次、依赖、回执和状态，不直接理解 Cryptomator 路径。不可把原有加密门控简单设为 true：加密目录指针/侧文件路径不是普通目录路径。
- 原生废纸篓为加密管理区的可恢复事务；普通直挂目录当前支持实际远端删除，不能无凭据宣称具有相同废纸篓语义。两种模式的数据安全约束（不误删、不覆盖、证据优先）必须一致，不要求后端物理操作完全相同。

## 验证方式

应用层：`scripts/test-direct-mapping.sh all` 只测隔离的明文 VFS/队列六协议；既有加密回归保持独立。真实挂载：`scripts/test-direct-mount-matrix.py` 验证同一原生 File Provider 域六种形态的新增、修改、复制、重命名、移动和删除，逐阶段记录真实明文远端内容、稳定标识、上传/下载/错误状态。实际 GUI 手势与 CLI 跨真实挂载的操作分别记录。未通过的阶段不重放，不假定本地成功即远端成功。
