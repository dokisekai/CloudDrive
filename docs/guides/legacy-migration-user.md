# v0.1.1 迁移 / Legacy migration

旧版原始安装包无法保证直接升级。**不要拖放覆盖、不要清空旧数据或未同步内容。**
1. 等待云端同步完成。另存旧 App、完整配置 plist、主程序与 Finder 扩展的数据容器（包括数据库、WAL 和缓存），将未同步的唯一文件导出并单独验证。
2. 旧版 App 和 Finder 扩展必须停止，保持完整备份。按新版安装说明安装有效签名应用，不创建或挂载新库，退出新版。
3. 维护者协助定位备份路径后，先运行包中的只读检查程序：
   ```bash
   bash inspect-legacy-v0.1.1.sh --fallback-snapshots \\
     --old-app "/path/to/saved/CloudDrive.app" \\
     --config-plist "/path/to/saved/preferences.plist" \\
     --data-root "/path/to/saved/main-data" \\
     --data-root "/path/to/saved/provider-data"
   ```
   实际数据根数与旧版存储状态有关。未确认的队列、损坏、未知状态、未同步文件均须先解决；不要删除原文件来使检查通过。
4. 仅当检查通过后，使用相同路径运行 `bash migrate-v0.1.1.sh --fallback-snapshots --development-launch-check ...`（将 ... 替换为上一步的完整参数），按脚本提示确认。脚本只导入可验证的配置，不接管旧域、不迁移密码和 OAuth、不同步旧队列、不删除云端。
5. 打开新版重新授权、解锁、逐一检查云端文件内容和数量，再决定如何处理已备份的旧数据。

实际原始 v0.1.1 二进制未签名且仅 Intel；Apple Silicon 实机曾无法正常启动。其同源码重签测试版本已验证配置导入、重新授权及云端文件下载一致性；这并非原始二进制原地升级或 Finder 缓存/固定下载继承保证。

English: back up the complete old app, preferences and both data containers, export local-only content, and stop the old app/extension. Install the signed replacement without creating vaults, quit it, run the read-only inspection above with actual backup paths, then run the one-time migrator only when validation succeeds. Reauthorize and verify remote files before mounting. Original unsigned v0.1.1 is not an in-place upgrade; domains, pins, credentials and local pending content are not imported. Contact the maintainer if validation refuses.
