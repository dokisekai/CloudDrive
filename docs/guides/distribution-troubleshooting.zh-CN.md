# CloudDrive 分发与故障排查

| 现象 | 安全处理 |
| --- | --- |
| macOS 拒绝首次启动 | 使用发布包完整解压后的脚本；只有系统提供正常允许启动选项时自行确认。证书撤销、损坏、恶意软件警告时停止，不绕过。 |
| 激活提示已有不同版本 | 等待同步完成，按升级指南运行 `bash activate.sh --upgrade`；原始 v0.1.1 走独立迁移。 |
| Finder 没有虚拟盘 | 确认库已添加、授权、解锁；Finder 设置 → 边栏 → 云端宗卷。检查系统选择的扩展路径。 |
| Finder 菜单仍旧 | 待文件操作结束后正常重新启动 Finder；不要强杀 fileproviderd，也不要删除系统域。 |
| 升级预检拒绝 | 保留全部应用、配置、队列与缓存；检查同步队列和系统权限。不删除数据来绕过预检。 |
| 网络/云端权限异常 | 核对连接地址、认证及服务端能力，续传前先保存本地唯一文件。OAuth 权限由供应商及账号决定。 |

只读诊断（在终端）：
```bash
pluginkit -m -v -i net.aabg.CloudDrive.CloudDriveFileProvider
pluginkit -m -v -i net.aabg.CloudDrive.QuickAction
codesign --verify --deep --strict /Applications/CloudDrive.app
```
完整性通过不等于证书未撤销，也不等于 macOS 已批准启动。开发签名版本激活脚本会分别检查这些状态。

如果需卸载，先检查所有库的未同步数据，单独备份本地唯一内容，在应用内正常卸载挂载并退出，再将 App 移至废纸篓。不要直接清空 App Group、钥匙串或 File Provider 系统数据库；清理数据属于独立操作，需确认没有唯一副本后按准确范围办理。
