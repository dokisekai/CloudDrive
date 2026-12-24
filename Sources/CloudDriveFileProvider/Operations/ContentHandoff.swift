import Foundation
import FileProvider
import UniformTypeIdentifiers
import CloudDriveCore

/// Creates a disposable clone; the system must never own the primary cached content.
enum ContentHandoff {
    static func create(from sourceURL: URL, domain: NSFileProviderDomain, fileExtension: String? = nil) throws -> URL {
        let tempDir = (try? NSFileProviderManager(for: domain)?.temporaryDirectoryURL()) ?? FileManager.default.temporaryDirectory
        let suffix = fileExtension.flatMap { ext in
            ext.count <= 12 && !ext.isEmpty && ext.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
            } ? "." + ext : nil
        } ?? ""
        let handoffURL = tempDir.appendingPathComponent("handoff_\(UUID().uuidString)" + suffix)
        if copyfile(sourceURL.path, handoffURL.path, nil, copyfile_flags_t(COPYFILE_CLONE)) != 0 {
            // Failed clone may leave an incomplete temporary target.
            if FileManager.default.fileExists(atPath: handoffURL.path) {
                try FileManager.default.removeItem(at: handoffURL)
            }
            do { try FileManager.default.copyItem(at: sourceURL, to: handoffURL) }
            catch { try? FileManager.default.removeItem(at: handoffURL); throw error }
        }
        return handoffURL
    }
}
