// Optional deletion-only regression entry. No real user vaults or remote
// credentials are used. Finder/FileProvider UI acceptance is separately listed
// in docs/encrypted-vault-delete-regression.md.
import Foundation
import Darwin
import CloudDriveContracts
import CloudDriveSync

private enum VaultDeleteRegressionGroup: String, CaseIterable {
    case crud, identity, directory, selection, recovery, presentation
}

/// Single entry for the standard encrypted-vault delete contract. Groups are
/// independently selectable so a small change need not run the full suite.
func runVaultDeleteOperationRegression() async throws {
    let prefix = "--vault-delete-group="
    let requested = CommandLine.arguments.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    let groups: [VaultDeleteRegressionGroup]
    if requested.isEmpty {
        groups = VaultDeleteRegressionGroup.allCases
    } else {
        guard requested.allSatisfy({ VaultDeleteRegressionGroup(rawValue: $0) != nil }) else {
            throw NSError(domain: "VaultDeleteOperationRegression", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Unknown deletion group. Use crud, identity, directory, selection, recovery, presentation."])
        }
        groups = VaultDeleteRegressionGroup.allCases.filter { requested.contains($0.rawValue) }
    }
    // TestsRunner-only feature admission for deterministic disposable fixtures.
    // The production app/extension ignore this variable.
    let previous = getenv("CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE").map { String(cString: $0) }
    setenv("CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE", "1", 1)
    defer {
        if let previous { setenv("CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE", previous, 1) }
        else { unsetenv("CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE") }
    }

    var failures: [String] = []
    for group in groups {
        print("=== VAULT DELETE REGRESSION: \(group.rawValue) ===")
        do {
            switch group {
            case .crud:
                // Basic provider capabilities: no lock/conditional-delete/MOVE.
                try await runStorageClientDefaultsConditionalWriteRegressionTests()
            case .identity:
                // Pristine uploads, pending edits, ordered generations,
                // same-name recreate, cancellation and exact-owner handoff.
                try runWALNamespaceDependencyRegression()
                try runQueueIdentityHandoffRegression()
                try runDeleteConflictRestoreProjectionRegression()
                try runDeleteConflictRestoreJournalRegression()
                try runQueueTimelinePropertyRegression()
            case .directory:
                // Format-8 long-name and directory metadata; empty/nonempty,
                // recursive tree/foreign member, exact snapshot and crash replay.
                try await runSettledDirectoryFormatProofRegression()
                try await runSettledDirectorySnapshotRegression()
                try await runUndispatchedDirectoryConflictRestoreRegression()
                try runDirectoryRestoreOverlayReleaseRegression()
                try await runVaultDirectoryStructureRegressionTests()
            case .selection:
                try await runSingleWriterDeleteSelectionFormatRegression()
            case .recovery:
                // Interrupted or uncertain responses never reissue a blind
                // destructive request; exact absence alone confirms deletion.
                try await runShortenedDeleteJournalRegression()
                try await runDeletionProofRecoveryRegressionTests()
                try await runInterruptedAcceptedOrdinaryDeleteRegression()
                try await runInterruptedAcceptedShortenedDeleteConflictRegression()
                try await runDeleteTombstoneWALRegressionTests()
            case .presentation:
                // Durable delete proof/conflict status, independent of upload.
                try runDeletionProofActivityRegression()
                try runSyncActivityRegressionTests()
                try runFileProviderPresentationRegressionTests()
            }
            print("PASS VAULT DELETE GROUP \(group.rawValue)")
        } catch {
            failures.append("\(group.rawValue): \(error)")
            print("FAIL VAULT DELETE GROUP \(group.rawValue): \(error)")
        }
    }
    guard failures.isEmpty else {
        throw NSError(domain: "VaultDeleteOperationRegression", code: 2,
                      userInfo: [NSLocalizedDescriptionKey: failures.joined(separator: "\n")])
    }
    print("VAULT DELETE REGRESSION PASSED: \(groups.map(\.rawValue).joined(separator: ", "))")
}
