import Foundation
import CloudDriveContracts

/// Live qualification only. All paths are under a fresh, random fixture root.
/// Never use this runner for a production vault or user files; a failure
/// preserves the exact fixture for inspection rather than blind recursion.
public struct CloudOAuthFixtureReport: Sendable {
    public let fixtureName: String
    public let completed: [String]
    public let blockers: [String]
    public let cleanedUp: Bool
    public let failedStage: String?
}

public enum CloudOAuthFixtureRunner {
    public static func run(provider: CloudOAuthProvider, client: any StorageClient,
                           progress: @escaping (String) -> Void) async -> CloudOAuthFixtureReport {
        let name = "CD-OAuth-QA-" + UUID().uuidString.lowercased()
        let root = "/" + name
        let a = root + "/source", b = root + "/target"
        let source = a + "/sample.bin", target = b + "/renamed.bin", duplicate = b + "/copy.bin"
        let movedFolder = root + "/moved-target", final = movedFolder + "/renamed.bin"
        var completed: [String] = [], blockers: [String] = []
        var stage = "fixture setup"
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        let first = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 17) })
        let second = Data((0..<7681).map { UInt8(truncatingIfNeeded: $0 &* 29 &+ 3) })
        let upload = local.appendingPathComponent("upload.bin"), read = local.appendingPathComponent("read.bin")
        defer { try? FileManager.default.removeItem(at: local) }
        func mark(_ s: String) { completed.append(s); progress(s) }
        func verify(_ path: String, bytes: Data) async throws {
            guard let found = try await client.currentResource(path: path),
                  !found.isDirectory, found.contentLength == Int64(bytes.count) else { throw StorageError.invalidOperation }
            _ = try await client.downloadFile(path: path, to: read, expectedETag: found.etag,
                                              maximumBytes: Int64(bytes.count)) { _ in }
            guard try Data(contentsOf: read) == bytes else { throw StorageError.invalidOperation }
        }
        func assertAbsent(_ path: String) async throws {
            guard try await client.currentResource(path: path) == nil else { throw StorageError.indeterminateMutation("Fixture resource remains") }
        }
        func deleteExactFile(_ path: String, bytes: Data) async throws {
            try await verify(path, bytes: bytes)
            guard let found = try await client.currentResource(path: path), !found.isDirectory else { throw StorageError.notFound }
            if client.requiresVersionedFileDelete {
                guard let tag = found.etag else { throw StorageError.notSupported("Missing fixture revision") }
                try await client.delete(path: path, expectedETag: tag)
            } else { try await client.delete(path: path) }
            try await assertAbsent(path)
        }
        do {
            try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
            try await assertAbsent(root)
            try await client.createDirectory(path: root)
            try await client.createDirectory(path: a); try await client.createDirectory(path: b)
            guard let rootItem = try await client.currentResource(path: root), rootItem.isDirectory else { throw StorageError.invalidOperation }
            mark("create folders")

            try Task.checkCancellation()
            stage = "upload and verify"
            try first.write(to: upload)
            let initialRevision: String?
            if provider == .googleDrive {
                // Raw experimental Google API smoke only; never promote a
                // preflight lookup to an atomic create-if-absent guarantee.
                try await assertAbsent(source)
                _ = try await client.uploadFile(localURL: upload, to: source, mode: .forceOverwrite) { _ in }
                initialRevision = nil
                blockers.append("Google conditional create/replace not qualified")
            } else {
                initialRevision = try await client.uploadFile(localURL: upload, to: source, mode: .createIfAbsent) { _ in }
                guard initialRevision != nil else { throw StorageError.invalidOperation }
            }
            try await verify(source, bytes: first); mark("upload/download byte equality")

            try Task.checkCancellation()
            stage = "modify and verify"
            try second.write(to: upload, options: .atomic)
            if let initialRevision {
                _ = try await client.uploadFile(localURL: upload, to: source, mode: .replace(expectedETag: initialRevision)) { _ in }
                do {
                    _ = try await client.uploadFile(localURL: upload, to: source, mode: .replace(expectedETag: initialRevision)) { _ in }
                    throw StorageError.invalidOperation
                } catch let error as StorageError where error.isPreconditionFailure {
                    mark("stale update rejected")
                }
            } else {
                _ = try await client.uploadFile(localURL: upload, to: source, mode: .forceOverwrite) { _ in }
            }
            try await verify(source, bytes: second); mark("modify/download byte equality")

            try Task.checkCancellation()
            stage = "move"
            try await assertAbsent(target)
            try await client.move(from: source, to: target)
            try await assertAbsent(source)
            try await verify(target, bytes: second); mark("raw move/rename")
            if provider == .googleDrive {
                blockers.append("Google exclusive copy/move and pinned version reads not qualified")
            } else {
                stage = "copy"
                try await assertAbsent(duplicate)
                try await client.copy(from: target, to: duplicate)
                try await verify(duplicate, bytes: second); mark("raw copy")
                stage = "delete copy"
                try await deleteExactFile(duplicate, bytes: second)
            }

            try Task.checkCancellation()
            stage = "move folder containing a file"
            try await assertAbsent(movedFolder)
            try await client.move(from: b, to: movedFolder)
            try await assertAbsent(b)
            try await verify(final, bytes: second)
            mark("raw nonempty folder rename")
            try Task.checkCancellation()
            stage = "delete target"
            if provider == .googleDrive, let google = client as? GoogleDriveStorageClient {
                // Qualification only: exact app-created synthetic file, recoverable
                // Trash, not a conditional permanent delete or production claim.
                try await verify(final, bytes: second)
                try await google.trashQualificationFixtureFile(rootName: name,
                    relativePath: "moved-target/renamed.bin", expectedContents: second)
                try await assertAbsent(final)
                mark("recoverable synthetic file trash and confirm absence")
                blockers.append("Google conditional delete not qualified")
            } else {
                try await deleteExactFile(final, bytes: second)
                mark("delete and confirm absence")
            }

            stage = "empty fixture cleanup"
            if provider == .googleDrive {
                // drive.file cannot prove that every child is visible. The
                // driver intentionally forbids folder DELETE, so don't bypass it.
                blockers.append("Google physical folder completeness/recursive delete not qualified; empty visible fixture retained for recoverable Trash cleanup")
                return .init(fixtureName: name, completed: completed, blockers: blockers,
                             cleanedUp: false, failedStage: nil)
            }
            guard provider == .dropbox, let dropbox = client as? DropboxStorageClient else { throw StorageError.invalidOperation }
            let scoped = try await dropbox.qualificationScopedClient(rootName: name)
            stage = "managed file move and verify"
            let tag = try await scoped.uploadFile(localURL: upload, to: "/source/managed.bin", mode: .createIfAbsent) { _ in }
            guard let tag, ContentRevision.sameStrongETag(try await scoped.verifyUploadedContent(localURL: upload, remotePath: "/source/managed.bin"), tag) else { throw StorageError.invalidOperation }
            let movedTag = try await scoped.moveWithRevision(from: "/source/managed.bin", to: "/moved-target/managed.bin", expectedETag: tag)
            guard let movedTag, try await scoped.currentResource(path: "/source/managed.bin") == nil,
                  ContentRevision.sameStrongETag(try await scoped.verifyUploadedContent(localURL: upload, remotePath: "/moved-target/managed.bin"), movedTag) else { throw StorageError.invalidOperation }
            mark("managed file move pinned bytes and source absence")
            stage = "nonempty folder delete refusal"
            do {
                try await scoped.delete(path: "/moved-target")
                throw StorageError.invalidOperation
            } catch StorageError.indeterminateMutation { }
            guard try await scoped.currentResource(path: "/moved-target/managed.bin") != nil else { throw StorageError.invalidOperation }
            mark("nonempty folder delete rejected")
            stage = "empty folder delete"
            try await scoped.delete(path: "/moved-target/managed.bin", expectedETag: movedTag)
            for path in ["/source", "/moved-target"] {
                guard try await scoped.listDirectoryPhysicalMetadata(path: path).isEmpty else { throw StorageError.invalidOperation }
                try await scoped.delete(path: path)
                guard try await scoped.currentResource(path: path) == nil else { throw StorageError.invalidOperation }
            }
            guard try await scoped.listDirectoryPhysicalMetadata(path: "/").isEmpty else { throw StorageError.invalidOperation }
            mark("scoped empty folders removed and confirmed absent")
            // The fixture root itself is intentionally outside the scoped client's
            // mutation authority; clean it using the provider's recoverable UI.
            return .init(fixtureName: name, completed: completed, blockers: blockers, cleanedUp: false, failedStage: nil)
        } catch {
            let status = (error as? StorageError)?.statusCode
            let safeStage = status.map { "\(stage) (HTTP \($0))" } ?? stage
            return .init(fixtureName: name, completed: completed, blockers: blockers,
                         cleanedUp: false, failedStage: safeStage)
        }
    }
}
