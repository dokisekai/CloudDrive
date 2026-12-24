import Foundation
import CloudDriveVFS
import CloudDriveSupport

func runIgnoreRulePerformanceRegressionTests() throws {
    let engine = IgnoreRuleEngine.shared
    let id = "ignore-perf-" + UUID().uuidString
    defer { engine.applyVaultRulesNonEmitting(vaultId: id, content: "") }
    func require(_ ok: Bool, _ message: String) throws {
        if !ok { throw NSError(domain: "IgnoreRulePerformanceRegression", code: 1,
                                userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    engine.applyVaultRulesNonEmitting(vaultId: id, content: "*.cdperf\n!keep.cdperf\n/nested/exact.data\ncache-perf/\n**/obj[12].bin")
    let cases: [(String, String, Bool)] = [
        ("sub/test.CDPERF", "test.CDPERF", true),
        ("sub/keep.cdperf", "keep.cdperf", false),
        ("nested/exact.data", "exact.data", true),
        ("other/exact.data", "exact.data", false),
        ("cache-perf/sub/data.bin", "data.bin", true),
        ("sub/obj1.bin", "obj1.bin", true),
        ("sub/obj3.bin", "obj3.bin", false)
    ]
    for _ in 0..<100 {
        for (path, name, expected) in cases {
            try require(engine.shouldIgnore(path: path, name: name, isDirectory: false, vaultId: id) == expected,
                        "Repeated rule semantics changed: " + path)
        }
    }
    try require(!engine.wouldIgnoreAfterRemovingExactFileRule(path: "nested/exact.data", name: "exact.data", vaultId: id),
                "Exact rule removal should permit file")
    try require(engine.wouldIgnoreAfterRemovingExactFileRule(path: "x.cdperf", name: "x.cdperf", vaultId: id,
                    vaultRuleContent: "*.cdperf\n/x.cdperf"), "Wildcard must remain effective")
    try require(engine.shouldIgnore(path: "nested/exact.data", name: "exact.data", isDirectory: false, vaultId: id),
                "Preview must not change live rules")
    engine.applyVaultRulesNonEmitting(vaultId: id, content: "!*.cdperf")
    try require(!engine.shouldIgnore(path: "sub/test.CDPERF", name: "test.CDPERF", isDirectory: false, vaultId: id),
                "Compilation cache must not cache decisions after edits")
    for category in Logger.Category.allCases {
        try require(!Logger.shouldRecord(.debug, category: category, verbose: false), "Release debug should be off")
        try require(!Logger.shouldRecord(.info, category: category, verbose: false), "Release info should be off")
        try require(Logger.shouldRecord(.warning, category: category, verbose: false), "Warnings must survive")
        try require(Logger.shouldRecord(.error, category: category, verbose: false), "Errors must survive")
        try require(Logger.shouldRecord(.debug, category: category, verbose: true), "Developer diagnostics remain")
        try require(Logger.shouldRecord(.success, category: category, verbose: false) == (category == .system),
                    "Release retains critical system successes only")
    }
    print("  ✅ IgnoreRulePerformance: repeated semantics, live reload, preview, release logger policy")
}
