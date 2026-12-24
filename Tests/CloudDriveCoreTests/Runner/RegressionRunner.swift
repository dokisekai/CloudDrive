import Foundation
import CloudDriveCore

struct RegressionSuite {
    let group: String
    let name: String
    let optional: Bool
    let timeline: Bool
    let run: () async throws -> Void

    init(_ group: String, _ name: String, optional: Bool = false, timeline: Bool = false,
         run: @escaping () async throws -> Void) {
        self.group = group
        self.name = name
        self.optional = optional
        self.timeline = timeline
        self.run = run
    }
}

enum SelectionError: Error {
    case invalidArguments([String])
    case invalidCatalog
}

extension RegressionCatalog {
    static func registeredOnce(_ name: String) -> Bool {
        [[], ["--regression-only"]].allSatisfy { args in
            (try? select(args).filter { $0.name == name }.count) == 1
        }
    }

    static func select(_ args: [String]) throws -> [RegressionSuite] {
        if args.isEmpty || args == ["--all"] || args == ["--regression-only"] || args == ["--webdav-only"] {
            let full = args.isEmpty || args == ["--all"]
            return suites.filter {
                !$0.optional && (full || $0.group != "Smoke") && (!$0.timeline || FileSlotTimelineFeature.isEnabled)
            }
        }
        if let flag = args.first, let names = presets[flag],
           args.count == 1 || (flag == "--vault-delete-only" && args.dropFirst().allSatisfy({ $0.hasPrefix("--vault-delete-group=") })) {
            return try names.map { name in
                guard let suite = suites.first(where: { $0.name == name }) else { throw SelectionError.invalidCatalog }
                return suite
            }
        }
        var selected = Set<String>()
        var rest = args[...]
        while let option = rest.popFirst() {
            guard let value = rest.popFirst(), option == "--group" || option == "--suite" else {
                throw SelectionError.invalidArguments(args)
            }
            for token in value.split(separator: ",", omittingEmptySubsequences: false) {
                let matches = suites.filter {
                    (option == "--group" ? $0.group : $0.name).lowercased() == token.lowercased()
                }
                guard !matches.isEmpty else { throw SelectionError.invalidArguments(args) }
                selected.formUnion(matches.map(\.name))
            }
        }
        return suites.filter { selected.contains($0.name) }
    }
}

private enum RegressionFailure: Error {
    case failedSuites([String])
}

func runRegressionTests(_ args: [String]) async throws {
    let suites = RegressionCatalog.suites
    try RegressionCatalog.validate()
    if args == ["--help"] || args == ["--list"] {
        print("test.sh [--all | --regression-only | --list | --group WebDAV,Cache | --suite WALScheduling]")
        print("可重复指定 --group 和 --suite，合并去重。* 仅专项，+ 全量时受时间线开关控制。")
        for (group, entries) in Dictionary(grouping: suites, by: \.group).sorted(by: { $0.key < $1.key }) {
            print("\(group): " + entries.map { $0.name + ($0.optional ? "*" : $0.timeline ? "+" : "") }.joined(separator: ", "))
        }
        print("Loopback 需通过对应 scripts/test-*-loopback.sh 或专用脚本准备本地服务。")
        print(RegressionCatalog.presets.keys.sorted().joined(separator: " "))
        return
    }
    try runTestProcessIsolationRegressionTests()
    try await runFixtureIfRequested(args)
    let plan = try RegressionCatalog.select(args)
    var failures: [String] = []
    for (index, suite) in plan.enumerated() {
        print("[\(index + 1)/\(plan.count)] \(suite.group)/\(suite.name)")
        do {
            try await suite.run()
        } catch {
            print("❌ \(suite.name) failed: \(error)")
            failures.append(suite.name)
        }
    }
    guard failures.isEmpty else {
        print("重跑失败套件 ./scripts/test.sh --suite " + failures.joined(separator: ","))
        throw RegressionFailure.failedSuites(failures)
    }
    print("✅ All reliability regressions passed (\(plan.count) suites)")
}
