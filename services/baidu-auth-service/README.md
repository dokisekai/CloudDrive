# CloudDrive Baidu Auth Service

独立的百度网盘 OAuth 鉴权与 `refresh_token` 轮换服务（零第三方依赖，Python 3 标准库实现）。

- `BAIDU_APP_KEY` 与 `BAIDU_CLIENT_SECRET` **仅保存在服务端环境变量**；
- macOS 客户端只需配置 `authServiceURL`（例如 `http://127.0.0.1:8787` 或你的 HTTPS 域名）和公开的 `appID`；
- 日志严禁打印任何 `access_token`、`refresh_token`、`app_key` 或 `client_secret`。

## 本地直接运行

```bash
cd services/baidu-auth-service
umask 077
cp -n .env.example .env
# 编辑 .env 填入你的百度开放平台 BAIDU_APP_ID / BAIDU_APP_KEY / BAIDU_CLIENT_SECRET
set -a && source .env && set +a
python3 server.py
```

## Docker 部署

```bash
cd services/baidu-auth-service
umask 077
cp -n .env.example .env
# 编辑 .env 填入凭据
docker compose up -d --build --wait
docker compose ps
```

默认只发布到本机 `127.0.0.1:8787`。CloudDrive 内置百度应用默认连接 `http://127.0.0.1:8787`，可以用 `CLOUDDRIVE_BAIDU_AUTH_URL` 覆盖默认值。已有自定义服务地址和个人应用直连配置保持不变。AppID 是公开标识，不能用于访问控制。公网访问请通过 **Cloudflare Tunnel（`cloudflared`）** 以 HTTPS 暴露，不要直接开放 `8787` 端口。

## 面向所有客户端的安全暴露（Cloudflare Tunnel）

桌面客户端分发后无法安全保存静态密钥，因此服务端采用**无状态 + 密钥仅驻留服务端 + 边端/源站多层防护**模型：

1. **网络隔离**：Docker 保持 `"127.0.0.1:8787:8787"`（容器 `read_only`、`cap_drop: [ALL]`、`no-new-privileges`），仅由独立的 `cloudflared` 容器（`--profile tunnel`）通过 Cloudflare Tunnel 转发至 `http://baidu-auth-service:8787`。
   - 在 Cloudflare Zero Trust → Networks → Tunnels 新建 Tunnel（如 `clouddrive-baidu-auth`），添加 **Public Hostname**：例如 `baidu-auth.example.invalid` → Service 填 `HTTP` `baidu-auth-service:8787`；
   - 将 Tunnel Token 写入本机 `.env` 的 `CLOUDFLARED_TUNNEL_TOKEN=`（不要提交或贴到聊天/日志），建议同时设置 `ALLOWED_HOSTS=baidu-auth.example.invalid,127.0.0.1:8787`；
   - 启动：`docker compose --profile tunnel up -d --build --wait`；
   - 长期对所有客户端开放时，把本目录与 `.env` 部署到 24 小时在线的 Linux VPS/NAS 执行同一条命令即可。
2. **源站内置防护**（环境变量可调）：
   - 按 IP + 全局滑窗限流（`TRUST_PROXY_HEADERS=1` 且仅当直连来源为回环/私网地址时信任 `CF-Connecting-IP`）：默认 `device` 10/min、`token` 30/min、`refresh` 20/min、`healthz` 60/min；
   - `ALLOWED_SCOPES`（默认 `basic,netdisk`）限制可申请的授权范围，并校验长度与控制字符；
   - `MAX_CONCURRENT_UPSTREAM`（默认 `16`）限制上游并发防资源耗尽；
   - 默认返回 `Cache-Control: no-store`、`X-Content-Type-Options: nosniff`、`Referrer-Policy: no-referrer`、`X-Frame-Options: DENY` 及 HSTS；
   - 可选 `ALLOWED_HOSTS` 限定域名、`AUTH_SERVICE_API_KEY` 切换为私有 Bearer 鉴权模式（公开发布给所有用户时留空）。
3. **Cloudflare 控制台建议**：SSL/TLS 设为 Full (Strict)、对子域关闭缓存、配置 WAF Rate Limiting 规则挡住边端洪水流量。
4. **客户端传输保护**：CloudDrive 客户端对非回环地址强制要求 `https://`，拒绝公网明文 `http://`。

未配置密钥时，容器仍会启动，Docker 健康检查会失败，授权请求返回 503。修改配置后需重新执行上述 Compose 命令以重建容器。健康检查只验证服务可响应且密钥非空，实际有效性需要通过百度授权验证。拥有 Docker 管理权限的用户可查看容器环境变量。

## 后台运行

容器使用 `restart: always`，Docker 引擎启动后自动恢复。macOS 使用 Docker Desktop 时，需要在用户登录后启动 Docker Desktop。可选用 Docker Desktop 自带的登录启动项，或通过当前用户的 LaunchAgent 执行 `docker desktop start --timeout 180`，二选一即可。容器自启无需 CloudDrive 正在运行。执行 `docker compose down` 删除容器后需重新部署。

## 回归测试

在服务目录运行 `python3 -m unittest -v test_server`（Python 3.11+）。测试在本机临时端口启动服务，模拟百度响应，不使用真实凭据。

## HTTP 接口

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| `GET` | `/healthz` | 健康检查与 `configured` 状态 |
| `POST` | `/v1/baidu/auth/device` | 申请百度设备码（`device_code` / `user_code`） |
| `POST` | `/v1/baidu/auth/token` | 用 `device_code` 换取 `access_token` / `refresh_token` |
| `POST` | `/v1/baidu/auth/refresh` | 用 `refresh_token` 轮换新令牌对 |

请求可附带 `X-App-ID` 请求头或 JSON 字段 `appId`，服务端若设置了 `BAIDU_APP_ID` 将校验一致性。

## 授权与自动刷新验收

1. 在 CloudDrive 点击「前往百度网盘授权」。客户端自动复制一次性授权码并打开百度官网。登录后粘贴授权码，核对应用并确认。默认无需填写地址、AppID 或密钥，其他连接方式位于「高级设置」。
2. 客户端轮询换取令牌。授权后查询网盘容量，确认访问令牌可以调用网盘 API。
3. Docker 服务按请求处理刷新，不保存账号令牌，也不定时续期。CloudDrive 主应用运行时会在剩余有效期低于 15 天时主动轮换。客户端在需要访问令牌且剩余有效期不超过 5 分钟时尝试刷新，收到令牌过期错误时也会触发刷新重试。调用方需保存最新返回的令牌对。
4. 使用独立测试授权验证刷新时，每轮使用上轮返回的刷新令牌，再用新的访问令牌查询容量。避免用生产客户端正在使用的刷新令牌做手动测试。

请勿将凭据、设备码或完整授权响应粘贴到 README、日志或提交记录中。


在仓库根目录运行 `./scripts/test.sh --baidu-auth-live` 可使用 Swift 客户端实测本机服务。按提示完成一次百度授权。测试使用独立临时数据库，先查询容量，再两次将本地令牌标记为过期，通过容量查询触发自动刷新并检查持久化版本。测试结束清理本地测试凭据，不会替客户端登录。
