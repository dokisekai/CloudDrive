import Foundation
import CloudDriveContracts

extension MountedStorageClient {
    struct MountedMember {
        let relative: String
        let directory: Bool
    }
    func snapshotMountedTree(_ root: URL) throws -> [MountedMember] {
        var output: [MountedMember] = []
        func visit(_ dir: URL, prefix: String, depth: Int) throws {
            guard depth <= 128 else { throw StorageError.invalidOperation }
            for item in try fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                try Task.checkCancellation()
                guard !NASFileTransaction.isReserved(item.lastPathComponent) else { throw StorageError.serverError(statusCode: 423, message: "Legacy NAS transaction artifact found in mounted data tree; manual recovery required") }
                guard NASFileTransaction.validComponent(item.lastPathComponent), output.count < 100_000, let info = try NASFileTransaction.statItem(item) else { throw StorageError.invalidOperation }
                let relative = prefix.isEmpty ? item.lastPathComponent : prefix + "/" + item.lastPathComponent
                let isDirectory = NASFileTransaction.isDirectory(info)
                guard isDirectory || NASFileTransaction.regular(info) else { throw StorageError.invalidOperation }
                output.append(MountedMember(relative: relative, directory: isDirectory))
                if isDirectory { try visit(item, prefix: relative, depth: depth + 1) }
            }
        }
        try visit(root, prefix: "", depth: 0)
        return output
    }
    func removeMountedTree(_ url: URL, transaction: URL) throws {
        let entries = try snapshotMountedTree(url)
        if entries.isEmpty { try fileManager.removeItem(at: url); return }
        let tombstone = transaction.appendingPathComponent("delete-" + UUID().uuidString)
        try NASFileTransaction.publish(url, to: tombstone, noReplace: true, cooperatingLease: true)
        do {
            for item in entries.reversed() {
                let target = tombstone.appendingPathComponent(item.relative)
                try Task.checkCancellation()
                // No recursive fallback on an unexpected member.
                if item.directory {
                    guard try fileManager.contentsOfDirectory(atPath: target.path).isEmpty else { throw StorageError.invalidOperation }
                }
                try fileManager.removeItem(at: target)
            }
            guard try fileManager.contentsOfDirectory(atPath: tombstone.path).isEmpty else { throw StorageError.invalidOperation }
            try fileManager.removeItem(at: tombstone)
        } catch { throw StorageError.indeterminateMutation("Mounted directory removed from original name; residual owned tombstone retained for recovery") }
    }

    func copyMountedTree(_ source: URL, _ destination: URL, root: URL) throws {
        guard source.path != destination.path, !destination.path.hasPrefix(source.path + "/") else { throw StorageError.invalidOperation }
        try withMountedMutation(dataRoot: root) { transaction in
            guard try NASFileTransaction.statItem(destination) == nil else { throw StorageError.serverError(statusCode: 412, message: "Mounted target exists") }
            let entries = try snapshotMountedTree(source)
            let parent = destination.deletingLastPathComponent()
            try requireNoMountedLegacyAncestors(parent, dataRoot: root)
            try requireNoMountedLegacyAncestors(source.deletingLastPathComponent(), dataRoot: root)
            try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
            let stage = transaction.appendingPathComponent("copy-" + UUID().uuidString)
            try fileManager.createDirectory(at: stage, withIntermediateDirectories: false)
            var publishing = false
            do {
                for entry in entries {
                    try Task.checkCancellation()
                    let src = source.appendingPathComponent(entry.relative), dst = stage.appendingPathComponent(entry.relative)
                    if entry.directory { try fileManager.createDirectory(at: dst, withIntermediateDirectories: false) }
                    else {
                        let revision = try NASFileTransaction.snapshot(src, to: dst, maximumBytes: nil, expected: nil, progress: {_ in})
                        var verified = false
                        // Some SMB servers update attributes after closing our own staging
                        // file. Retry only verification of this unique owned file.
                        for attempt in 0..<4 {
                            do { verified = try NASFileTransaction.revision(dst) == revision; break }
                            catch let e as StorageError where e.statusCode == 412 && attempt < 3 { Thread.sleep(forTimeInterval: 0.05) }
                        }
                        guard verified else { throw StorageError.indeterminateMutation("Mounted copy bytes not verified") }
                    }
                }
                publishing = true
                try NASFileTransaction.publish(stage, to: destination, noReplace: true, cooperatingLease: true)
            } catch {
                if !publishing { try? fileManager.removeItem(at: stage) }
                else { throw StorageError.indeterminateMutation("Mounted directory publication unverified") }
                throw error
            }
        }
    }
}
