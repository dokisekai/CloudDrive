extension RegressionCatalog {
    // 在执行任何套件前检查入口，避免专项参数拼错时意外触发全量。
    static func validate() throws {
        let names = suites.map { $0.name.lowercased() }
        let full = try select([]).map(\.name)
        guard Set(names).count == names.count, !full.isEmpty,
              try select(["--all"]).map(\.name) == full,
              try select(["--regression-only"]).map(\.name) == select([]).filter({ $0.group != "Smoke" }).map(\.name),
              try select(["--group", "queue", "--suite", "WALScheduling,WALScheduling"]).map(\.name)
                == suites.filter({ $0.group == "Queue" }).map(\.name),
              (try? select(["--group", "missing"])) == nil,
              (try? select(["--suite"])) == nil,
              (try? select(["--unknown"])) == nil
        else { throw SelectionError.invalidCatalog }

        for (flag, entries) in presets {
            guard !entries.isEmpty, Set(entries).count == entries.count,
                  try select([flag]).map(\.name) == entries else { throw SelectionError.invalidCatalog }
        }
    }
}
