# CloudDrive

[English](README.md) · [官网](https://clouddrive.aabg.net) · [版本下载](https://github.com/dokisekai/CloudDrive/releases) · [文档中心](docs/README.md) · [语言支持](docs/guides/languages.md)

**面向 Cryptomator 与通用网盘的原生 macOS File Provider。** 通过「访达」浏览、按需读取及管理加密库和非加密直连库，无需内核扩展或第三方 FUSE。

## v0.2.0：从 WebDAV 预览版到多协议 Finder 云盘

**建议使用 v0.2.0（build 50）**；v0.1.1 为早期预览版，仅保留作历史参考。新版延续 Cryptomator 和原生 Finder 按需下载的设计，同时扩展存储后端、完善文件操作、同步可靠性和安装升级流程。

### 与 v0.1.1 的主要区别

| 能力 | v0.1.1 | v0.2.0 |
| --- | --- | --- |
| 存储连接 | 以 WebDAV 为主 | WebDAV、S3 兼容、SMB2/3、FTP、显式 FTPS、NFSv3 六种标准协议；新增受资格限制的 Google Drive / Dropbox OAuth 驱动 |
| 挂载方式 | 以 Cryptomator 加密库为主 | Cryptomator Format 7/8（新建 Format 8）与非加密直连库；按后端能力选择 |
| 访达文件操作 | 原生占位文件与基础同步 | 完善文件和目录的创建、编辑、上传下载、复制、移动、重命名、批量和多层级删除 |
| 本地文件状态 | 按需下载、移除下载 | 完善保留下载 / 取消保留、系统云端状态、传输进度及目录状态 |
| 删除与恢复 | 早期删除恢复设计 | Finder 废纸篓、还原、正式删除；完善嵌套目录、混合文件选区和传输中删除的处理 |
| 同步可靠性 | 早期事务同步 | 持久队列、操作顺序与身份校验、上传下载并发、失败退避重试及中断恢复 |
| 数据保护与空间 | 早期缓存管理 | 统一加密库规则、远端核对、长文件名与目录处理；确认上传后回收冗余暂存 |
| 应用体验 | 基础管理及菜单栏 | 加密库/直连库分类、网盘管理、传输进度、活动记录、设置与 82 种语言资源 |
| 安装和升级 | 原始发布包未签名，仅 Intel | Apple Development 签名的 Universal 2 安装包，安装激活、升级预检、失败保护及旧版配置迁移 |

### 现在可以做什么

- **直接在 Finder 中管理文件**：打开和按需下载云端文件，复制粘贴、编辑、改名、移动、删除文件及嵌套文件夹；使用 Finder 的废纸篓与还原流程。
- **兼容 Cryptomator 加密库**：打开其他 Cryptomator 客户端创建的 Format 7/8 保险库，或创建 Format 8；文件内容和名称按加密库格式保存，统一处理加密路径与目录标识。搭配具备合格存储能力的 WebDAV 聚合服务也可以使用。
- **管理本地空间**：由 File Provider 管理已下载的文件；现在下载、移除下载、保留下载和取消保留下载提供按需访问与离线保留选择。菜单、云朵及进度指示由 macOS 和扩展的实际状态决定。
- **非加密云盘直连**：将合格服务上的普通目录挂载到 Finder，无需先创建加密库；此模式不会加密远端内容或文件名。
- **传输与恢复**：上传和下载共享可设置的最大并发配置，显示文件及目录传输进度、任务与活动；失败自动重试，持久化操作在断网或应用重启后可继续处理。实际并发取决于后端和文件操作的一致性要求。
- **更安全的更新**：安装升级脚本校验签名身份、扩展、数据库、队列和未同步数据；验证不通过则停止更新。已验证的同身份升级保留 Finder 挂载域，无需用户自行重签。

### 需要了解的限制

- 非 WebDAV 标准后端需要通过相应资格验证。Google Drive / Dropbox 受 OAuth 授权范围、服务限制和写入资格影响；OneDrive 暂不对外展示。
- 建议同一时间只有一台设备写入。目前不能承诺所有服务的跨设备并发、事务原子性、断点续传、包文件或符号链接均适用。
- 在云端同步完成之前，不建议修改正在移动的源目录，也不建议反复创建、删除同名副本。永久删除不保证可恢复。
- 原始 v0.1.1 不可直接覆盖为 v0.2.0，应先备份并按下方迁移指南操作；开发签名未经公证，不保证在所有 Mac 上都可安装。

[完整发布说明](docs/releases/v0.2.0.md) · [变更记录](CHANGELOG.md) · [build 50 验收记录](docs/testing/v0.2.0-build50-validation.md)

本分支是公开源码发布快照；真实 OAuth 注册和官方签名材料不随源码公开。参见 [公开构建指南](docs/guides/public-source-build.md)。

## 支持的存储与边界

| 协议 | 适用范围 |
| --- | --- |
| WebDAV | 标准直连，加密库及普通直连库 |
| S3 兼容对象存储 | 后端须通过资格校验 |
| SMB2/3 | 原生直连，需独立协作写入命名空间与资格校验 |
| FTP / 显式 FTPS | 资格校验；明文 FTP 仅用于可信内网或安全隧道 |
| NFSv3 | 资格校验；AUTH_SYS 仅用于可信网络或安全隧道 |
| Dropbox / Google Drive | 已接入 OAuth 驱动，授权范围和实际写资格受供应商限制 |
| OneDrive | 未通过实测前暂不展示 |

详见 [协议能力矩阵](docs/architecture/storage-matrix.md)、[驱动合同](docs/architecture/storage-driver-contract.md)。直连库本身**不加密**；不保证任意服务器、账号或所有并发情况均有生产写入能力。百度网盘原生直连已停用，建议使用标准协议服务。

## 安装与升级

支持 macOS 15.1+，Apple Silicon 及 Intel。预编译安装包使用有效 Apple Development 签名，未公证；无须 Xcode 或自行重签。正常启动许可由 macOS 决定。遇到签名无效、证书撤销或恶意软件提示应停止。

完整解压 ZIP，在该目录打开终端。首次安装：

```bash
bash activate.sh
```

后续同签名、兼容数据结构的安全升级，先等同步完成并备份本地唯一数据：

```bash
bash activate.sh --upgrade
```

**不要拖放覆盖旧版。** 原始未签名 Intel v0.1.1 须单独迁移配置并重新授权，不保证旧系统域、下载和保留下载状态、未同步数据继承。参阅 [安装升级指南](docs/guides/upgrade-guide.zh-CN.md)、[使用指南](docs/guides/usage-guide.zh-CN.md) 与 [故障排查](docs/guides/distribution-troubleshooting.zh-CN.md)。

同步不能替代备份。升级前请备份尚未上传的唯一数据和保险库。

## 开发与验证

- 日常通过 Xcode 打开 CloudDrive.xcodeproj，直接 Run、加载扩展并做针对性访达测试。
- 使用隔离合成库，只运行本次改动相关回归。例如 `bash scripts/test.sh --suite CreateAcceptance`。
- 正式验收才执行全量计划 `bash scripts/test-reliability-gates.sh all`；真实访达界面、云端字节及密文核对独立于自动用例。
- 正式打包需显式递增 build：`CLOUDDRIVE_PACKAGE_BUILD_NUMBER=<new-number> bash scripts/package.sh Release`；用户端无需重新签名。

[开发与签名标准](docs/development/README.md) · [回归测试中心](docs/testing/README.md) · [架构中心](docs/architecture/README.md)

## 项目结构

| 路径 | 职责 |
| --- | --- |
| Sources/ | 应用、File Provider、加密、VFS、同步、持久化和网盘驱动 |
| Native/ | SMB/NFS 原生桥与可复现补丁 |
| Config/ | 构建及 OAuth 配置模板；本地凭据忽略入库 |
| Tests/ | 隔离回归测试与验收夹具 |
| scripts/ | 编译、测试、打包、激活、升级和迁移 |
| docs/ | 使用、架构、开发、测试、发布与历史资料 |
| website/ | 静态官网 |

## 语言支持

CloudDrive 包含 **82 套本地化资源**（80 个语言／地区变体及两个兼容目录），覆盖英语、简繁中文、日语、韩语、西班牙语、葡萄牙语、德语、法语、阿拉伯语、印地语、俄语等。

查看[完整支持语言列表](docs/guides/languages.md)，在设置 → 通用中切换应用显示语言。

## 许可证

组合应用采用 [AGPLv3](LICENSE)，原 MIT 版权声明保存在 [LICENSE-MIT.txt](LICENSE-MIT.txt)，既有历史版本的许可不变。见 [CryptoLib 许可](https://github.com/cryptomator/cryptolib-swift) 及 [公开构建指南](docs/guides/public-source-build.md)。
