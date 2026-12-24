# CloudDrive 官网

静态网站位于项目根目录 `website/`。中文使用原路径（如 `/privacy/`），英文使用 `/en/`（如 `/en/privacy/`）。两端共享样式、演示脚本和图像资源，页面内语言入口互相对应。政策 URL 保持稳定，政策内容须同步维护。

开发预览：`cd website && python3 -m http.server 18083 --bind 127.0.0.1`。

专项验收（项目根目录）：
- `python3 scripts/test-website-i18n.py`
- `node --check website/site.js`
- 浏览器验证首页的下载/移除下载演示、功能页协议切换、政策语言切换，以及小屏导航。

部署：`docker compose -f deploy/website/compose.yml up -d`。容器只读挂载静态网站，连接既有 Docker 网络；公网由已有 Cloudflare Tunnel 的独立主机路由指向 `http://clouddrive-website:8080`，DNS 为代理 CNAME。静态文件编辑即时生效，不需重启 Tunnel 或其他容器。不要将仓库根目录、配置、密钥或构建目录暴露到网站。

公网验收：`https://clouddrive.aabg.net/`、`/en/`、`/privacy/`、`/en/privacy/`、`/terms/`、`/en/terms/`、`/health`。
