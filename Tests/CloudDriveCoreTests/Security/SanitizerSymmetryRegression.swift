import Foundation
import CloudDriveCore

// DEF-091 回归：pan123 脱敏范式对称统一（AD-14 方案 C）
//
// 缺陷：StorageConfiguration.replacingSecret 的 .pan123 分支旧实现（L96-105）虽在
//   secret 空时清 clientSecret/accessToken，但非空回填分支用混合条件
//   `!c.clientSecret.isEmpty || c.accessToken == nil`，未与 secret getter 回退优先级
//   （clientSecret → accessToken → ""）对称，且与同源 DEF-006 已落地的 baidupan
//   全字段对称范式（AD-14 R-1 方案 C）风格不统一。pan123 后端当前禁用
//   （AGENTS.md），无活跃泄漏路径，但 Contracts 共享层仍 live——SavedDriveSanitizer
//   （DEF-092）的脱敏判据结构性锚定 replacingSecret，范式不齐即维护盲区。
//
// 修复（方案 C 范式统一）：pan123 分支非空回填改为按 getter 回退优先级三分支对称
//   （clientSecret → accessToken → else 回填 clientSecret），清理分支字段类型对称
//   （clientSecret="" String、accessToken=nil Optional），风格+注释对齐 baidupan 分支。
//
// 本套件验证 pan123 与 baidupan 双分支对称清理/回填范式一致（AD-14 方案 C 不变量）。
// 注意：本套件不注册进 main.swift 回归链（DEF-091 pan123 后端禁用，独立验证套件），
// 仅随 swift build 编译保证类型/范式正确性，由人工/质量门按需触发运行。
//
// 覆盖断言：
//   T-1  pan123 withoutSecrets → clientSecret=="" && accessToken==nil（对称清理）
//   T-2  pan123 clientSecret 非空 → replacingSecret("X") → clientSecret=="X"、accessToken 不变（注入主字段不回归）
//   T-3  pan123 clientSecret 空 + accessToken 非空 → replacingSecret("X") → accessToken=="X"（回退回填次字段）
//   T-4  pan123 clientSecret 空 + accessToken nil → replacingSecret("X") → clientSecret=="X"（else 回填主字段）
//   T-5  baidupan withoutSecrets → 四字段全清（AD-14 方案 C 参考范式不变量）
//   T-6  baidupan 非空回填三分支对称（clientSecret → refreshToken → else 回填 clientSecret）
//   T-7  pan123/baidupan 脱敏幂等：withoutSecrets 二次脱敏 = 首次脱敏（清洁态再脱敏零变更）

private enum SanitizerSymmetryTestFailure: Error { case assertion(String) }

public func runSanitizerSymmetryRegressionTests() throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("⚖️  Running Sanitizer Symmetry Regressions (DEF-091)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    func require(_ value: Bool, _ message: String) throws {
        if value {
            print("  ✅ [SanitizerSymmetry] PASSED: \(message)")
        } else {
            print("  ❌ [SanitizerSymmetry] FAILED: \(message)")
            throw SanitizerSymmetryTestFailure.assertion(message)
        }
    }

    // ─────────────────────────────────────────────────────────────────
    // T-1：pan123 withoutSecrets → clientSecret=="" && accessToken==nil（对称清理）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-1: pan123 withoutSecrets → clientSecret empty + accessToken nil (symmetric clear)")
        let config: StorageConfiguration = .pan123(
            Pan123StorageConfig(clientID: "cid", clientSecret: "secret_cs", accessToken: "secret_at", rootFolderID: 0)
        )
        guard case .pan123(let c) = config.withoutSecrets else {
            throw SanitizerSymmetryTestFailure.assertion("T-1: sanitized config is not .pan123")
        }
        try require(c.clientSecret == "", "T-1: pan123 clientSecret == \"\" after withoutSecrets")
        try require(c.accessToken == nil, "T-1: pan123 accessToken == nil after withoutSecrets")
        try require(c.clientID == "cid", "T-1: pan123 clientID preserved (non-secret)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-2：pan123 clientSecret 非空 → replacingSecret("X") → clientSecret=="X"、accessToken 不变
    // （注入主字段分支 = getter 回退优先级 1，不误写 accessToken）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-2: pan123 replacingSecret(\"X\") with non-empty clientSecret → injects clientSecret, accessToken unchanged")
        let config: StorageConfiguration = .pan123(
            Pan123StorageConfig(clientID: "cid", clientSecret: "orig_cs", accessToken: "orig_at", rootFolderID: 0)
        )
        guard case .pan123(let orig) = config else {
            throw SanitizerSymmetryTestFailure.assertion("T-2: base config is not .pan123")
        }
        try require(!orig.clientSecret.isEmpty, "T-2: precondition — pan123 clientSecret is non-empty")

        guard case .pan123(let injected) = config.replacingSecret("X") else {
            throw SanitizerSymmetryTestFailure.assertion("T-2: replaced config is not .pan123")
        }
        try require(injected.clientSecret == "X", "T-2: pan123 clientSecret == \"X\" after replacingSecret(\"X\")")
        try require(injected.accessToken == orig.accessToken, "T-2: pan123 accessToken unchanged (no injection regression)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-3：pan123 clientSecret 空 + accessToken 非空 → replacingSecret("X") → accessToken=="X"
    // （回退回填次字段分支 = getter 回退优先级 2）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-3: pan123 replacingSecret(\"X\") with empty clientSecret + non-empty accessToken → injects accessToken")
        let config: StorageConfiguration = .pan123(
            Pan123StorageConfig(clientID: "cid", clientSecret: "", accessToken: "orig_at", rootFolderID: 0)
        )
        guard case .pan123(let c) = config.replacingSecret("X") else {
            throw SanitizerSymmetryTestFailure.assertion("T-3: replaced config is not .pan123")
        }
        try require(c.accessToken == "X", "T-3: pan123 accessToken == \"X\" after replacingSecret(\"X\") (fallback backfill)")
        try require(c.clientSecret == "", "T-3: pan123 clientSecret remains \"\" (not over-injected)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-4：pan123 clientSecret 空 + accessToken nil → replacingSecret("X") → clientSecret=="X"
    // （else 回填主字段分支 = getter 回退优先级末段，回填主字段 clientSecret）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-4: pan123 replacingSecret(\"X\") with empty clientSecret + nil accessToken → injects clientSecret (else branch)")
        let config: StorageConfiguration = .pan123(
            Pan123StorageConfig(clientID: "cid", clientSecret: "", accessToken: nil, rootFolderID: 0)
        )
        guard case .pan123(let c) = config.replacingSecret("X") else {
            throw SanitizerSymmetryTestFailure.assertion("T-4: replaced config is not .pan123")
        }
        try require(c.clientSecret == "X", "T-4: pan123 clientSecret == \"X\" after replacingSecret(\"X\") (else backfill to main field)")
        try require(c.accessToken == nil, "T-4: pan123 accessToken remains nil (not written to secondary field)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-5：baidupan withoutSecrets → 四字段全清（AD-14 方案 C 参考范式不变量）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-5: baidupan withoutSecrets → all four secret fields cleared (AD-14 reference)")
        let config: StorageConfiguration = .baidupan(
            BaiduPanStorageConfig(clientSecret: "secret_cs", refreshToken: "secret_refresh", accessToken: "secret_access", expiresAt: Date())
        )
        guard case .baidupan(let c) = config.withoutSecrets else {
            throw SanitizerSymmetryTestFailure.assertion("T-5: sanitized config is not .baidupan")
        }
        try require(c.clientSecret == "", "T-5: baidupan clientSecret == \"\" after withoutSecrets")
        try require(c.refreshToken == "", "T-5: baidupan refreshToken == \"\" after withoutSecrets")
        try require(c.accessToken == "", "T-5: baidupan accessToken == \"\" after withoutSecrets")
        try require(c.expiresAt == nil, "T-5: baidupan expiresAt == nil after withoutSecrets")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-6：baidupan 非空回填三分支对称（clientSecret → refreshToken → else 回填 clientSecret）
    // （验证 AD-14 参考范式的回填对称性，作为 pan123 T-2/T-3/T-4 的对照基准）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-6: baidupan replacingSecret(\"X\") three-branch symmetric backfill (AD-14 reference)")

        // 6a：clientSecret 非空 → 回填 clientSecret
        let cfgA: StorageConfiguration = .baidupan(
            BaiduPanStorageConfig(clientSecret: "orig_cs", refreshToken: "orig_refresh", accessToken: "", expiresAt: nil)
        )
        guard case .baidupan(let a) = cfgA.replacingSecret("X") else {
            throw SanitizerSymmetryTestFailure.assertion("T-6a: replaced config is not .baidupan")
        }
        try require(a.clientSecret == "X", "T-6a: baidupan clientSecret == \"X\" (priority 1 backfill)")

        // 6b：clientSecret 空 + refreshToken 非空 → 回填 refreshToken
        let cfgB: StorageConfiguration = .baidupan(
            BaiduPanStorageConfig(clientSecret: "", refreshToken: "orig_refresh", accessToken: "", expiresAt: nil)
        )
        guard case .baidupan(let b) = cfgB.replacingSecret("X") else {
            throw SanitizerSymmetryTestFailure.assertion("T-6b: replaced config is not .baidupan")
        }
        try require(b.refreshToken == "X", "T-6b: baidupan refreshToken == \"X\" (priority 2 backfill)")

        // 6c：clientSecret 空 + refreshToken 空 → else 回填 clientSecret
        let cfgC: StorageConfiguration = .baidupan(
            BaiduPanStorageConfig(clientSecret: "", refreshToken: "")
        )
        guard case .baidupan(let c2) = cfgC.replacingSecret("X") else {
            throw SanitizerSymmetryTestFailure.assertion("T-6c: replaced config is not .baidupan")
        }
        try require(c2.clientSecret == "X", "T-6c: baidupan clientSecret == \"X\" (else backfill to main field)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-7：pan123/baidupan 脱敏幂等（清洁态再脱敏零变更）
    // （SavedDriveSanitizer DEF-092 不变量：脱敏幂等性结构性锚定 replacingSecret）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-7: pan123/baidupan withoutSecrets idempotency (clean state re-sanitize = zero change)")

        let pan123: StorageConfiguration = .pan123(
            Pan123StorageConfig(clientID: "cid", clientSecret: "secret_cs", accessToken: "secret_at", rootFolderID: 0)
        )
        let pan123Once = pan123.withoutSecrets
        let pan123Twice = pan123Once.withoutSecrets
        try require(pan123Once == pan123Twice, "T-7: pan123 withoutSecrets idempotent (once == twice)")

        let baidupan: StorageConfiguration = .baidupan(
            BaiduPanStorageConfig(clientSecret: "secret_cs", refreshToken: "secret_refresh", accessToken: "secret_access", expiresAt: Date())
        )
        let baidupanOnce = baidupan.withoutSecrets
        let baidupanTwice = baidupanOnce.withoutSecrets
        try require(baidupanOnce == baidupanTwice, "T-7: baidupan withoutSecrets idempotent (once == twice)")
    }

    print("✅ All sanitizer symmetry regressions passed")
}
