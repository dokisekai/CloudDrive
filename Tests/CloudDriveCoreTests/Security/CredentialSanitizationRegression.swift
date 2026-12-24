import Foundation
import CloudDriveCore

// DEF-006 回归：baidupan 凭据脱敏泄露（replacingSecret 对称清理）
//
// 缺陷：StorageConfiguration.replacingSecret 的 .baidupan 分支旧实现仅清 clientSecret，
//   完全未碰 refreshToken / accessToken / expiresAt。secret getter 将 refreshToken 视为
//   可回退秘密（L81-84），却不在脱敏时清除 → refreshToken 经 withoutSecrets 逃逸清理，
//   随 DriveStore JSON 落盘明文，违反 AGENTS.md ded7b34 红线「禁止明文 JSON 存机密」。
//
// 修复（方案 C）：replacingSecret baidupan 分支全字段对称清理（secret 空时四字段全清）+
//   非空回填分支按 getter 回退优先级对称回填（clientSecret → refreshToken → else）。
//
// 覆盖断言（对应分析 §7 T-1~T-5、T-4b 直接断言）：
//   T-1  withoutSecrets 后 JSON 中 refreshToken 值为 ""（且不含 "secret_refresh" 子串）
//   T-2  withoutSecrets 后 clientSecret=="" && refreshToken=="" && accessToken=="" && expiresAt==nil
//   T-3  clientSecret 非空时 replacingSecret("X") → clientSecret=="X"、refreshToken 不变（注入不回归）
//   T-4  clientSecret 空+refreshToken 非空时 replacingSecret("X") → refreshToken=="X"
//   T-4b clientSecret 与 refreshToken 双空时 replacingSecret("X") → clientSecret=="X"（else 回填分支直接断言，review 🟡-1 溯源）
//   T-5  webdav/s3/smb/ftp/local 五型 withoutSecrets 不回归（password/secretKey 清空、local 无变化）
//
// 传递覆盖（chief 已裁准）：
//   T-6  DriveStore.add → persist() 落盘 JSON 中 refreshToken 0 命中——DriveStore 在 CloudDriveApp
//        target，CloudDriveTestsRunner 不可达；T-1+T-2 已证 withoutSecrets 对 baidupan 清空 refreshToken，
//        DriveStore.persist() 唯一脱敏入口即 withoutSecrets，传递覆盖成立。改 Package.swift 超范围锁。
//   T-9  configWithSecret(for:) 回填后 clientSecret 回填到位——回填链 = replacingSecret(secret)，
//        T-4b 已证 else 分支（双空→clientSecret 回填）= DriveStore.configWithSecret 真实路径
//        （guard 要求 secret 为空即双空，else 唯一可达），传递覆盖成立。
//   T-7  7 处 withoutSecrets 消费点语义不回归 = swift build 编译通过 + 全量 test.sh 绿。
//   T-8  BaiduPanStorageClient.init 不经 config.refreshToken 取凭据 = 静态 grep 证伪（分析 §2.3 已验）。
//   T-10 ./scripts/test.sh exit 0。

private enum SanitizationTestFailure: Error { case assertion(String) }

public func runCredentialSanitizationRegressionTests() throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🔒 Running Credential Sanitization Regressions (DEF-006)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    func require(_ value: Bool, _ message: String) throws {
        if value {
            print("  ✅ [CredentialSanitization] PASSED: \(message)")
        } else {
            print("  ❌ [CredentialSanitization] FAILED: \(message)")
            throw SanitizationTestFailure.assertion(message)
        }
    }

    // 基准 baidupan 配置：显式传入合成 clientSecret / refreshToken / accessToken，不依赖内置凭证。
    let baseConfig: StorageConfiguration = .baidupan(
        BaiduPanStorageConfig(clientSecret: "synthetic_client_secret", refreshToken: "secret_refresh", accessToken: "secret_access", expiresAt: Date())
    )

    // ─────────────────────────────────────────────────────────────────
    // T-1：withoutSecrets 后 JSON 中 refreshToken 值为 ""（且不含 "secret_refresh"）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-1: withoutSecrets → JSON refreshToken field is empty string")
        let sanitized = baseConfig.withoutSecrets
        let data = try JSONEncoder().encode(sanitized)
        let jsonString = String(data: data, encoding: .utf8) ?? ""

        // StorageConfiguration 为含 associated value 的 enum，Swift 合成 Codable 编码为
        // {"baidupan": {"_0": {<BaiduPanStorageConfig 字段>}}} —— 内层 _0 才是 config dict。
        let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let baidupanWrapper = parsed?["baidupan"] as? [String: Any]
        let baidupanDict = baidupanWrapper?["_0"] as? [String: Any]
        let refreshTokenValue = baidupanDict?["refreshToken"] as? String

        try require(refreshTokenValue == "", "T-1: JSON refreshToken field == \"\" after withoutSecrets")
        try require(!jsonString.contains("secret_refresh"), "T-1: JSON does not contain \"secret_refresh\" substring")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-2：withoutSecrets 后四字段全空态
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-2: withoutSecrets → all baidupan secret fields cleared")
        guard case .baidupan(let c) = baseConfig.withoutSecrets else {
            throw SanitizationTestFailure.assertion("T-2: sanitized config is not .baidupan")
        }
        try require(c.clientSecret == "", "T-2: clientSecret == \"\" after withoutSecrets")
        try require(c.refreshToken == "", "T-2: refreshToken == \"\" after withoutSecrets")
        try require(c.accessToken == "", "T-2: accessToken == \"\" after withoutSecrets")
        try require(c.expiresAt == nil, "T-2: expiresAt == nil after withoutSecrets")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-3：clientSecret 非空时 replacingSecret("X") → clientSecret=="X"、refreshToken 不变
    // （注入语义不回归：非空 secret 回填到 clientSecret 分支，不误写 refreshToken）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-3: replacingSecret(\"X\") with non-empty clientSecret → injects clientSecret, refreshToken unchanged")
        // baseConfig 的 clientSecret 默认 = builtInClientSecret（非空）
        guard case .baidupan(let orig) = baseConfig else {
            throw SanitizationTestFailure.assertion("T-3: base config is not .baidupan")
        }
        try require(!orig.clientSecret.isEmpty, "T-3: precondition — base config clientSecret is non-empty")

        guard case .baidupan(let injected) = baseConfig.replacingSecret("X") else {
            throw SanitizationTestFailure.assertion("T-3: replaced config is not .baidupan")
        }
        try require(injected.clientSecret == "X", "T-3: clientSecret == \"X\" after replacingSecret(\"X\")")
        try require(injected.refreshToken == orig.refreshToken, "T-3: refreshToken unchanged (no injection regression)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-4：clientSecret 空 + refreshToken 非空时 replacingSecret("X") → refreshToken=="X"
    // （回退回填分支：secret getter 回退优先级 clientSecret → refreshToken，回填对称）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-4: replacingSecret(\"X\") with empty clientSecret + non-empty refreshToken → injects refreshToken")
        let config: StorageConfiguration = .baidupan(
            BaiduPanStorageConfig(clientSecret: "", refreshToken: "orig_refresh", accessToken: "", expiresAt: nil)
        )
        guard case .baidupan(let c) = config.replacingSecret("X") else {
            throw SanitizationTestFailure.assertion("T-4: replaced config is not .baidupan")
        }
        try require(c.refreshToken == "X", "T-4: refreshToken == \"X\" after replacingSecret(\"X\") (fallback backfill)")
        try require(c.clientSecret == "", "T-4: clientSecret remains \"\" (not over-injected)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-4b：clientSecret 与 refreshToken 双空时 replacingSecret("X") → clientSecret=="X"
    // （else 回填分支：secret getter 回退优先级末段，回填主字段 clientSecret）
    // 覆盖 else 回填分支 = DriveStore.configWithSecret 对脱敏配置回填的真实路径（review 🟡-1）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-4b: replacingSecret(\"X\") with empty clientSecret + empty refreshToken → injects clientSecret (else branch)")
        // 其余字段走默认（appID/appKey/appFolderName/rootPath/accessToken/expiresAt 等），expiresAt 保持 nil
        let config: StorageConfiguration = .baidupan(
            BaiduPanStorageConfig(clientSecret: "", refreshToken: "")
        )
        guard case .baidupan(let c) = config.replacingSecret("X") else {
            throw SanitizationTestFailure.assertion("T-4b: replaced config is not .baidupan")
        }
        try require(c.clientSecret == "X", "T-4b: clientSecret == \"X\" after replacingSecret(\"X\") (else backfill to main field)")
        try require(c.refreshToken == "", "T-4b: refreshToken remains \"\" (not written to secondary field)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-5：webdav/s3/smb/ftp/local 五型 withoutSecrets 不回归
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-5: webdav/s3/smb/ftp/local withoutSecrets — no regression")

        // webdav: password 清空
        let webdav = StorageConfiguration.webdav(
            WebDAVStorageConfig(baseURL: "https://dav.example.com", username: "u", password: "secret_pass")
        )
        guard case .webdav(let wc) = webdav.withoutSecrets else {
            throw SanitizationTestFailure.assertion("T-5: webdav sanitized is not .webdav")
        }
        try require(wc.password == "", "T-5: webdav password cleared")
        try require(wc.username == "u", "T-5: webdav username preserved (non-secret)")

        // s3: secretKey 清空
        let s3 = StorageConfiguration.s3(
            S3StorageConfig(bucket: "bkt", accessKey: "ak", secretKey: "sk")
        )
        guard case .s3(let sc) = s3.withoutSecrets else {
            throw SanitizationTestFailure.assertion("T-5: s3 sanitized is not .s3")
        }
        try require(sc.secretKey == "", "T-5: s3 secretKey cleared")
        try require(sc.accessKey == "ak", "T-5: s3 accessKey preserved (non-secret)")

        // smb: password 清空
        let smb = StorageConfiguration.smb(
            SMBStorageConfig(host: "nas.local", share: "Data", username: "u", password: "secret_pass")
        )
        guard case .smb(let mc) = smb.withoutSecrets else {
            throw SanitizationTestFailure.assertion("T-5: smb sanitized is not .smb")
        }
        try require(mc.password == "", "T-5: smb password cleared")
        try require(mc.username == "u", "T-5: smb username preserved (non-secret)")

        // ftp: password 清空
        let ftp = StorageConfiguration.ftp(
            FTPStorageConfig(host: "ftp.example.com", username: "u", password: "secret_pass")
        )
        guard case .ftp(let fc) = ftp.withoutSecrets else {
            throw SanitizationTestFailure.assertion("T-5: ftp sanitized is not .ftp")
        }
        try require(fc.password == "", "T-5: ftp password cleared")
        try require(fc.username == "u", "T-5: ftp username preserved (non-secret)")

        // local: 无秘密字段，withoutSecrets 应返回自身（无变化）
        let local = StorageConfiguration.local(
            LocalStorageConfig(path: "/tmp/local_test")
        )
        guard case .local(let lc) = local.withoutSecrets else {
            throw SanitizationTestFailure.assertion("T-5: local sanitized is not .local")
        }
        try require(lc.path == "/tmp/local_test", "T-5: local path unchanged (no secret to clear)")
    }

    print("✅ All credential sanitization regressions passed")
}
