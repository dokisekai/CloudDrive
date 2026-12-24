final class SmokeChecks {
    private var passed = 0
    var failed = 0

    func check(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ PASS: \(name)")
            passed += 1
        } else {
            print("  ❌ FAIL: \(name)")
            failed += 1
        }
    }

    func finish() throws {
        print("🏁 Test Results: \(passed) passed, \(failed) failed")
        if failed > 0 { throw Failure.assertions(failed) }
    }

    private enum Failure: Error { case assertions(Int) }
}
