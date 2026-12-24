# 原生 OAuth 云盘接入（开发与资格审查）

现有 Cryptomator 加密库、持久队列和 File Provider 的生产资格门禁保持原样。新增 OneDrive、Dropbox、Google Drive 的低层 API 驱动及 OAuth PKCE 连接验证。不能把 OAuth 成功或 API 返回 2xx 当作加密库正式资格。无需架设 OAuth 中转服务器。

## 官方 SDK

- OneDrive：官方 MSAL 2.19.2 授权，Graph v1.0 REST 文件端点（官方 Graph SDK 未提供 Swift）；资格流程清理 MSAL 私有临时账户缓存，不进入持久写入阶段。
- Dropbox：SwiftyDropbox 10.2.4。严格 Range 与最大字节范围等 SDK 未提供的控制使用既有最小原生传输，普通 SDK 文件操作和分片走官方客户端。
- Google Drive：GoogleAPIClientForREST 5.5.1（GTLRDrive），使用 SDK 请求和媒体传输参数，保留限长磁盘下载控制。

## 开发者注册

| 提供商 | 注册 | 回调与权限 |
| --- | --- | --- |
| OneDrive | Microsoft Entra 应用注册，支持个人 Microsoft 和组织账号的公共桌面应用 | `msauth.net.aabg.CloudDrive://auth`（macOS MSAL 公共客户端）。资格验证只请求委派 Microsoft Graph Files.Read；正式写入权限另行验证，不使用 client secret。 |
| Dropbox | Dropbox App Console，Scoped access。选择 Full Dropbox 或 App Folder 由兼容性与最小授权决定；现有库访问需要 Full Dropbox。 | `http://127.0.0.1:53682/oauth2/callback`。files.metadata.read/write、files.content.read/write、account_info.read；PKCE 与 offline refresh，不需要 App secret。 |
| Google Drive | Google Cloud 项目，启用 Drive API，OAuth Desktop app；测试模式仅批准的测试用户。 | `http://127.0.0.1:53683/oauth2/callback`；Google 桌面 loopback。优先 drive.file 非敏感范围（仅 app 创建或用户明确授权文件），若需要访问已有加密库须另行验证所有后代访问权限。 |

官方资料：
- https://learn.microsoft.com/en-us/entra/identity-platform/scenario-desktop-app-registration
- https://learn.microsoft.com/en-us/entra/identity-platform/reply-url
- https://developers.dropbox.com/oauth-guide
- https://developers.google.com/identity/protocols/oauth2/native-app
- https://developers.google.com/workspace/drive/api/guides/api-specific-auth

## 资格顺序

1. 注册应用，确认开发者账号及授权范围；系统浏览器 PKCE、随机 state、本机监听、取消及过期；连接验证只读，令牌暂不持久化。
2. 接入真实隔离目录，验证分页、同名大小写、路径规范、账号身份、限流、文件大小、断网/恢复、上传下载内容校验，禁止使用业务数据测试。验证 refresh token 轮换，并沿用共享加密凭据存储；扩展进程和主应用共享账户身份及并发刷新规则。
3. 证明父目录/对象身份、条件写和删除、版本锁定下载、无覆盖移动、空目录安全删除以及远端缺失证据。不得将普通查询后的无条件写当成服务器 CAS；不得把有限 OAuth 可见性当作完整远端列表。
4. 仅在完成上述能力后，将驱动纳入标准配置与运行时工厂的资格门禁，然后验证真实加密密文和独立解密的内容、可靠队列及 Finder 场景（创建/上传/下载/修改/移动重命名/复制/废纸篓/恢复/删除、进度、断网和重启）。
5. 正式启用需独立通过资格；失败只保留开发验证入口，不允许静默放宽现行同步策略。

### 需重点审查的协议差异

- OneDrive：上传会话建立时的条件不一定代表提交时版本比较；签名下载 URL 不直接证明请求固定到指定版本。
- Dropbox：文件 rev 可用于严格条件更新；移动/复制条件不足；case-insensitive 路径可能与 Cryptomator 大小写敏感的密文名称不兼容。
- Google Drive：父目录内允许重名；drive.file 可见性受 OAuth 授权限制；不能凭部分列表判定远端不存在或安全递归删除。

日常仅用 Xcode Run 和本轮专项测试；当前未进行发布安装、推送或生产启用。

## 当前开发注册状态（2026-12-24）

- Google CloudDrive 独立项目已创建，Drive API 已启用。桌面 OAuth 客户端已创建，外部测试模式仅一个用户；drive.file 已保存为非敏感范围。未激活付费账户、未发布 OAuth 应用。未来应为正式发布分设项目，遵守 Google 的验证和 API 配额规则。
- Dropbox CloudDrive Vault by AABG 已创建，完整 Dropbox 访问类型，公开客户端 PKCE 已启用，本机回调已注册，文件 metadata/content read/write 与默认 account_info.read 已保存。没有申请永久删除、分享或团队管理权限。正式开放额外用户或申请 Production approval 另行按平台规则执行。
- Microsoft 登录和应用注册暂未完成。MSAL 授权适配等待真实 client ID。
- 应用 ID 是公开客户端标识，不是访问令牌；开发者凭据、Google 客户端 secret 及用户令牌均不纳入 Git。当前仅授权连接验证，正式加密库挂载仍关闭。

## 统一注册配置与发布流程

- 公共注册数据只从 `Config/CloudOAuthRegistrations.plist` 管理：`qualification` 与 `production` 是独立集合。正式集合仅登记经确认可公开授权的 OAuth 客户端；不得将注册元数据当作协议资格或绕过平台发布状态。
- Google Desktop 注册的 client credential 由本机 `Config/CloudOAuth.local.plist` 提供（权限 0600，Git 忽略，按 client ID 精确匹配）。其他提供商使用公开客户端 ID；所有用户帐号 token、密码、OAuth 授权码禁止存入该文件。Desktop 凭据用于已安装的公开客户端，随最终签名包分发，不能被当成保密服务器凭据。
- Xcode app target 运行生成器 `scripts/prepare-cloud-oauth-config.py`，仅为当前选定 profile 生成签名包资源，无凭据输出/日志。日常 Xcode Run 默认资格验证 profile；`scripts/package.sh` 严格指定 production 并验证产物 profile；未配置的提供商不出现为可连正式库。
- 用户选择网盘后只点击授权，不展示 App key / Client ID / 回调地址 / Google Desktop 凭据输入。资格验证不持久化真实帐号 token 或挂载；待协议取得正式写入资格后，账户令牌由项目已有共享加密凭据存储管理，不进入公共注册文件。
- 用 `python3 scripts/test-cloud-oauth-registration.py` 独立运行合成配置回归。当前验证结果包括开发凭据注入、正式凭据隔离、无正式注册时空配置、拒绝明文宽权限及拒绝账户 token 字段。
- MSAL framework 同签名身份嵌入，正式打包由签名脚本从内向外签名，并随分发附各官方 SDK 许可证。

## 2026-12-24 实际资格验证（未取得生产资格）

- Xcode Run：已验证 Google Drive、Dropbox 一键授权及读取。Microsoft 尚待实际授权。
- Dropbox 独立合成目录：创建、上传下载字节一致、旧版本更新拒绝、修改、移动、复制、非空目录重命名、文件删除与缺失确认均通过；空目录清理拒绝（未显式启用协作命名空间），未宣布通过。
- Google 独立合成目录：创建、上传下载字节一致通过；修改阶段 HTTP 400，待定位修复与复测；不放开正式库。
- 加密账户存储专项：独立 fixture 中真实 SQLite/SecureEnvelope、并发刷新去重、持久轮换、失败保守处理、重启恢复、多进程锁及进程异常终止通过；尚未接入真实账户持久化，MSAL 后台授权另行设计。

- 本轮两个实际隔离目录通过官方网页精确确认后移至可恢复回收站；未清空回收站。Google 小文件覆盖已改官方 SDK media-only PATCH，重复本地 URL 改用实时 stat；0 字节、7681 字节及大文件分片模拟专项通过，等待最新 Xcode 版真实云端复测。

### 第二轮实际 Google 复测（18:24）

最新 Xcode Run 版：创建目录、上传下载字节一致、覆盖修改下载字节一致、文件移动重命名、非空文件夹重命名全部通过。删除阶段因驱动无法提供条件删除版本而拒绝；隔离目录已通过网页移入可恢复回收站。未启用生产资格。后续范围仅限网盘文件驱动及其专项测试，不改现有 StorageClient 契约、加密层、Finder 和队列。

- Google 驱动专项可恢复删除：仅同一会话创建并验证的随机合成目录中的文件，按确切 ID、名称、父目录、标记、字节长度及 SHA-256 证明后移动至回收站；专项 SDK 回归已过。Dropbox 在新合成根内显式协作模式追加条件移动、非空目录拒删及空目录删除验证。两者均不宣称通用原子性或开启正式库。

- OneDrive 文件驱动：删除不存在为幂等成功；按 ID 删除后确认路径缺失，不重复删除重建项。移动核验 ID、父目录、名称、目标版本和源缺失；不支持未验证的仅大小写重命名；复制使用临时文件独占提交，递归部分完成标记为不确定。8 组模拟接口专项通过，真实账号待授权。
- Google 原生文件复制：按精确源 ID、预生成目标 ID、私有标记和 SHA-256 测试，异常或重名不盲删，目录/条件复制未取得资格，官方 SDK 专项通过。

### Dropbox 第二轮真实专项（18:32）

11 项通过：创建目录、上传下载字节一致、旧版本更新拒绝、覆盖修改字节一致、移动重命名、复制、非空目录重命名、文件删除及缺失确认、精确版本移动及目标校验、拒绝非空目录直接删除、限定测试根内空目录删除及缺失确认。空根目录已由官方网页可恢复删除，未动其他数据。

### Google 第三轮真实专项（18:34）

6 项全部通过：创建目录、上传下载字节一致、覆盖修改下载字节一致、移动重命名、非空目录重命名、精确合成文件可恢复删除与缺失确认。隔离根已通过官方网页移到回收站。原生单文件复制通过 SDK 模拟专项，未做真实云端复制复测；目录完整性/条件删除与版本锁定能力不虚称。OneDrive 没有真实云端实测，按要求不在用户界面显示；保留驱动、SDK 及回归用例。

### 2026-12-24 公开 OAuth 配置（与加密库资格分开）

- Google Cloud Console 已切换 External / In production；仅请求非敏感 `drive.file`，敏感和受限范围为空，验证中心确认不需要范围审核。品牌展示另需项目所有者验证授权根域名；它不是公开 OAuth 用户资格的前置条件。
- Dropbox 已允许公开账号自助 OAuth（开发用户 1/500），应用未完成不限量 Production approval。达到 50 个关联用户后须按平台规定及时申请；正式审核还需可供评审的真实客户端或集成演示。
- 已将两家允许公众授权的现有公开应用 ID 写入统一 `production` 注册集合。该集合只描述签名包的 OAuth 注册元数据；不代表协议写入资格，不能据此开放 StorageType、持久队列、Finder、回收站或凭据持久化。OneDrive 仍无注册。
- 普通账号不需要创建开发者应用或输入 Client ID / App key / Client secret。构建机必须提供 Google Desktop 注册元数据（已有 Git 忽略的 owner-only 配置），签名包生成器只嵌入所需的公开桌面客户端注册信息。不分发用户账号令牌。
- 当前正式产品的原生驱动尚未获得生产挂载资格；保持其正式入口关闭。待驱动、持久化凭据和完整真实 Finder 验收通过后，正式授权入口使用统一的 production 注册，而不是用户自建应用。签名包发布之前需用一名未加入测试名单且明确同意的账号做实际授权与隔离能力验证。
