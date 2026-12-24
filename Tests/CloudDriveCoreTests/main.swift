import Foundation

Task {
    do {
        try await runRegressionTests(Array(CommandLine.arguments.dropFirst()))
        exit(0)
    } catch {
        print("❌ \(error)")
        exit(1)
    }
}

RunLoop.main.run()
