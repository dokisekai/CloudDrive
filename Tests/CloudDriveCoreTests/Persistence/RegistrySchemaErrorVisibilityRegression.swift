import Foundation

// DEF-078 回归：RegistryDB.setupSchema try? 静默吞错 → Logger.error 可观测性补全
//
// 缺陷背景（DEF-078 / F-RD-02）：
//   setupSchema 原先用三处 try? 静默吞掉建库/建表失败，registry.db 无法打开或建表
//   prepare 失败时无任何线索，排查困难。本任务为三处 try? 的失败分支补 Logger.error。
//
// 范围纪律（AD-13 O-3）：
//   setData/setString 的 throws/Bool 重构【不做】——已挂账 AD-13 O-3，防范围蔓延；
//   本任务仅在 setupSchema 补 Logger.error 可观测性，setData/setString 保持原 void 签名。
//
// 测试形态——静态锚（static anchor）：
//   运行期触发建库/建表失败需注入损坏 db 句柄或 mock SQLiteConnection，构造过重且
//   跨进程共享 registry.db 有污染风险；参照 SecureEnvelopeRegression T-11/T-13 先例，
//   AC「错误可见」由源码 Logger.error 存在性保障（静态核验源码文案）。
//
// 覆盖断言：
//   T-1  getHandle 失败分支含 Logger.error（建库失败可观测）
//   T-2  PRAGMA busy_timeout prepare 失败分支含 Logger.error（建表失败可观测）
//   T-3  CREATE TABLE kv prepare 失败分支含 Logger.error（建表失败可观测）
//   T-4  三处 Logger.error 均带 // DEF-078 标记（可追溯）
//   T-5  setData/setString 签名保持 void 非 throws（AD-13 O-3 范围锁未越界）
//   T-6  setData/setString 注释登记了「throws/Bool 重构不做」范围裁决
//   T-7  setData/setString 既存 Logger.error（DEF-015 成果）未回归丢失
//
// 注册状态：不注册——本套件为静态锚，runRegistrySchemaErrorVisibilityRegressionTests()
// 未在 main.swift 双注册块登记（防 DEF-216 族注册区撞车；tester 可按需手动调用）。

private enum RegistrySchemaTestFailure: Error { case assertion(String) }

func runRegistrySchemaErrorVisibilityRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🛢️ Running RegistryDB setupSchema Error Visibility Regressions (DEF-078)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw RegistrySchemaTestFailure.assertion(description) }
        checks += 1
        print("  ✅ [DEF-078] PASSED: \(description)")
    }

    // 静态锚：读取 RegistryDB.swift 源码核验 Logger.error 文案存在性
    let regPath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Persistence/RegistrySchemaErrorVisibilityRegression.swift",
        with: "Sources/CloudDriveSecurity/Vault/Registry/RegistryDB.swift")
    let regSource = try String(contentsOfFile: regPath, encoding: .utf8)

    // T-1: getHandle 失败分支含 Logger.error（建库失败可观测）
    try expect(
        regSource.contains("Logger.shared.error(.database, \"RegistryDB.setupSchema: getHandle failed") &&
        regSource.contains("database creation failed; registry.db could not be opened"),
        "T-1: setupSchema getHandle 失败分支含 Logger.error（建库失败可观测）")

    // T-2: PRAGMA busy_timeout prepare 失败分支含 Logger.error（建表失败可观测）
    try expect(
        regSource.contains("Logger.shared.error(.database, \"RegistryDB.setupSchema: PRAGMA busy_timeout prepare failed"),
        "T-2: setupSchema PRAGMA prepare 失败分支含 Logger.error（建表失败可观测）")

    // T-3: CREATE TABLE kv prepare 失败分支含 Logger.error（建表失败可观测）
    try expect(
        regSource.contains("Logger.shared.error(.database, \"RegistryDB.setupSchema: CREATE TABLE kv prepare failed"),
        "T-3: setupSchema CREATE TABLE prepare 失败分支含 Logger.error（建表失败可观测）")

    // T-4: 三处 Logger.error 均带 // DEF-078 标记（可追溯）
    let def078MarkerCount = regSource.components(separatedBy: "// DEF-078").count - 1
    try expect(
        def078MarkerCount >= 3,
        "T-4: setupSchema 三处改动均带 // DEF-078 标记（实测 \(def078MarkerCount) 处 ≥3）")

    // T-5: setData/setString 签名保持 void 非 throws（AD-13 O-3 范围锁未越界）
    //   setData 仍为 `public func setData(_ key: String, _ data: Data) {`（无 throws）
    //   setString 仍为 `public func setString(_ key: String, _ value: String) {`（无 throws）
    let setDataNotThrows = regSource.contains("public func setData(_ key: String, _ data: Data) {")
    let setStringNotThrows = regSource.contains("public func setString(_ key: String, _ value: String) {")
    let noSetDataThrows = !regSource.contains("public func setData(_ key: String, _ data: Data) throws")
    let noSetStringThrows = !regSource.contains("public func setString(_ key: String, _ value: String) throws")
    try expect(
        setDataNotThrows && setStringNotThrows && noSetDataThrows && noSetStringThrows,
        "T-5: setData/setString 签名保持 void 非 throws（AD-13 O-3 范围锁未越界）")

    // T-6: setData/setString 注释登记了「throws/Bool 重构不做」范围裁决
    try expect(
        regSource.contains("throws/Bool 重构不做") && regSource.contains("AD-13 O-3 已挂账"),
        "T-6: setData/setString 注释登记 throws/Bool 重构不做（AD-13 O-3 范围裁决可追溯）")

    // T-7: setData/setString 既存 Logger.error（DEF-015 成果）未回归丢失
    try expect(
        regSource.contains("RegistryDB.setData: encryption unavailable") &&
        regSource.contains("RegistryDB.setString: encryption unavailable"),
        "T-7: setData/setString 既存 Logger.error（DEF-015 成果）未回归丢失")

    print("✅ DEF-078 RegistryDB setupSchema error visibility regressions: \(checks) checks passed")
}
