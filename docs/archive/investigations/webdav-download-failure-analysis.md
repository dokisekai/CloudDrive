# WebDAV 下载失败根因深度分析

## 问题概述

访达下载加密文件时持续失败，错误码 -1004（serverUnreachable），HTTP 500。

## 根因链条

### 第一层：Alist 对条件 GET 的支持缺陷

**现象**：
- 带 `If-Match` 头的 GET 请求返回 500
- 响应体固定 21 字节 = `"Internal Server Error"`（Go net/http 默认错误串）
- 不带 `If-Match` 的 GET 正常返回 200

**根因**：
Alist 作为 WebDAV 代理层，对条件请求（`If-Match`/`If-None-Match`）支持不完整。当需要向上游存储（如百度网盘）取数时，条件请求路径出错，但 Alist 吞掉了错误细节，只返回通用的 500。

**证据**：
```
[2026-12-21T09:51:52Z] [⚠️ WARNING] WebDAV: Server returned status 500 
[GET host=alist.example.invalid segments=8 lens=[3,4,8,4,1,2+2] contentLength=21 server=nginx]
```

- `server=nginx`：nginx 只是反向代理，透传后端响应
- `contentLength=21`：固定错误信封，非偶发
- 16/16 全是 GET，0 条 PROPFIND → 列目录正常，只有读文件体失败

### 第二层：CloudDrive appex 路径的必然性

**现象**：
- 11 次失败全部走 `source=appex mode=full`
- 1 次成功走 `source=app mode=preview`

**根因**：
`FetchContents.swift:83` 的逻辑：
```swift
let expected = requestedETag(requestedVersion, fileId: effectiveId, remoteETag: item.etag) ?? item.etag
```

`?? item.etag` 意味着只要文件有 etag，`expected` 必非 nil，appex 路径**必然**添加 `If-Match` 头。这解释了为什么所有 appex 下载都失败，而非部分失败。

**对比**：
- preview 路径调用 3 参重载，`expectedETag` 缺省 = nil → 不发 `If-Match` → 成功
- appex 路径显式传 `expected` → 发 `If-Match` → 500

### 第三层：ETag 格式不一致

**现象**：
实施降级方案后，下载仍失败，报 412 错误。

**根因**：
ETag 比较逻辑太严格。两处比较都使用直接字符串比较：
1. WebDAV 层：`http.value(forHTTPHeaderField: "ETag") != expectedETag`
2. FileProvider 层：`deliveredETag != expected`

ETag 格式可能不同：
- 强 ETag：`"abc123"`
- 弱 ETag：`W/"abc123"`
- 元数据可能存储不带引号的版本

直接比较会因格式差异而失败。

## 修复方案

### 1. If-Match 降级（WebDAV 层）

**文件**：`Sources/CloudDriveStorage/WebDAV/WebDAVClient+Transfers.swift`

**策略**：
- 带 `If-Match` 的 GET 失败（5xx）时，降级为无条件 GET
- 下载后仍验证 ETag，不一致则报 412 冲突
- 412（真实冲突）不触发降级

**实现**：
```swift
if let expectedETag = expectedETag {
    do {
        return try await downloadFileWithConditionalGET(...)
    } catch let error as WebDAVError {
        if case .serverError(let code) = error, [500, 502, 503, 504].contains(code) {
            Logger.shared.warning(.webdav, "Conditional GET failed with \(code); falling back...")
            return try await downloadFileUnconditional(...)
        }
        throw error
    }
}
```

### 2. ETag 规范化比较（两层）

**新增函数**：
```swift
public func normalizeETag(_ tag: String) -> String {
    var normalized = tag.trimmingCharacters(in: .whitespacesAndNewlines)
    if normalized.hasPrefix("W/") {
        normalized = String(normalized.dropFirst(2))
    }
    if normalized.count >= 2, normalized.hasPrefix("\""), normalized.hasSuffix("\"") {
        normalized = String(normalized.dropFirst().dropLast())
    }
    return normalized
}
```

**应用位置**：
1. WebDAV 层：三处 ETag 比较（条件 GET、降级路径、Range 下载）
2. FileProvider 层：`FetchContents.swift:126`

## 影响范围

### 正面影响
- ✅ 访达下载恢复正常
- ✅ 只影响读取路径（GET），写入路径（PUT/DELETE）仍强制条件写
- ✅ 下载后仍验证 ETag，语义安全

### 潜在风险
- ⚠️ 降级路径绕过了服务端的条件检查
- ⚠️ 如果文件在降级期间被修改，客户端验证可能漏掉
- ⚠️ 依赖 ETag 格式的一致性（规范化后）

## 长期建议

### 1. 向 Alist 报告
Alist 对条件 GET 的支持缺陷是根本问题。建议：
- 报告给 Alist 维护者
- 提供复现步骤（带 `If-Match` 的 GET 请求）
- 期待上游修复

### 2. 监控降级触发频率
如果降级频繁触发，说明 Alist 问题持续存在。建议：
- 监控日志中 `falling back to unconditional GET` 的频率
- 如果比例高，考虑联系 Alist 或更换存储后端

### 3. ETag 格式审计
检查元数据中 ETag 的存储格式，确保一致性：
- 审计 `FileMetadata.etag` 和 `FileMetadata.remoteETag` 的写入路径
- 确保所有 ETag 都带引号（符合 RFC 7232）

### 4. 测试覆盖
添加测试用例覆盖：
- 条件 GET 失败后的降级路径
- ETag 格式差异（带引号 vs 不带、弱 ETag）
- 412 冲突不触发降级

## 验证结果

- ✅ 编译成功
- ✅ 部署完成
- ✅ 离线测试通过（`--webdav-boundary-only` EXIT=0）
- ✅ 访达下载恢复正常（用户确认）

## 时间线

| 时间 | 事件 |
|------|------|
| 2026-12-21 09:35 | 首次发现 500 错误，定位到 If-Match |
| 2026-12-21 09:49 | 实施降级方案，首次部署 |
| 2026-12-21 09:51 | 发现 ETag 比较问题（WebDAV 层） |
| 2026-12-21 09:53 | 发现 ETag 比较问题（FileProvider 层） |
| 2026-12-21 09:54 | 用户确认下载恢复正常 |

## 结论

**根因**：Alist 对 `If-Match` 条件 GET 支持不完整，返回 500。

**触发条件**：CloudDrive appex 路径必然添加 `If-Match` 头（`?? item.etag` 逻辑）。

**修复策略**：降级为无条件 GET + 客户端 ETag 验证 + ETag 格式规范化。

**长期方案**：等待 Alist 修复，或更换存储后端。