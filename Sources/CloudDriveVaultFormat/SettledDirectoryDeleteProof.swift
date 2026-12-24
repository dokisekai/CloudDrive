import Foundation
import CloudDriveContracts

/// This typed absence is emitted only after the original UUID, deterministic
/// wrapper, pinned pointer/version and optional name have all been proved.
private struct VerifiedDirectoryCreationBackupMissing: Error, Equatable, LocalizedError {
    let directoryId: String
    let name: String
    let parentId: String
    let entryPath: String
    let contentPath: String
    let pointerETag: String
    let nameETag: String?
    var errorDescription: String? { "Verified directory creation has no encrypted ID backup" }
}

/// A read-only format proof, captured before a settled deletion can become an
/// accepted local mutation. No later listing may add a path or substitute a
/// newer remote revision. The durable journal owns all physical execution.
public extension CryptomatorFormat {
    func prepareSettledDirectoryDeletePhysicalProofs(snapshot: AcceptedDirectoryDeleteSnapshot,
                                                      operationId: String,
                                                      deferredObjectIDs: Set<String> = [],
                                                      directoryCreationReceipts: [String: DirectoryCreationPhysicalReceipt] = [:],
                                                      additionalKnownEntryPaths: [String: Set<String>] = [:],
                                                      allowAuthenticatedLegacyParentBackup: Bool = false,
                                                      allowLocalOnlyAbsenceProof: Bool = false,
                                                      confirmedHistoricalLegacyParents: [String: Set<String>] = [:],
                                                      strictBackupOwners: Set<String> = []) async throws -> [AcceptedDirectoryPhysicalDeleteProof] {
        let storage = managedMoveProofStorage
        let base = managedMoveProofBasePath
        let entries = snapshot.entries
        let failure = StorageError.indeterminateMutation("Directory snapshot has incomplete or changed physical ownership")
        guard storage.requiresETagForUpdate, base != "/", UUID(uuidString: operationId) != nil,
              snapshot.snapshotComplete, snapshot.root.isDirectory, snapshot.root.objectId != "ROOT",
              !snapshot.vaultId.isEmpty, !entries.isEmpty, entries.count <= 100_000,
              base.hasPrefix("/"), base.split(separator: "/").allSatisfy({
                  $0 != "." && $0 != ".." && !$0.contains("\u{0}") && !$0.contains("\\")
              }),
              Set(entries.map(\.objectId)).count == entries.count,
              Set(entries.map(\.stableId)).count == entries.count,
              entries.allSatisfy({ (!$0.localOnly || (allowLocalOnlyAbsenceProof && $0.acceptedETag == nil && $0.predecessorOperationId == nil)) && !$0.objectId.isEmpty && !$0.stableId.isEmpty && !$0.parentId.isEmpty &&
                  !$0.name.isEmpty && $0.name != "." && $0.name != ".." && !$0.name.contains("/") && !$0.name.contains("\u{0}") }) else {
            throw StorageError.notSupported("Complete settled directory proof requires verified non-root remote ownership")
        }
        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.objectId, $0) })
        guard confirmedHistoricalLegacyParents.allSatisfy({ byID[$0.key]?.isDirectory == true }),
              strictBackupOwners.allSatisfy({ byID[$0]?.isDirectory == true }) else { throw failure }
        guard byID[snapshot.root.parentId] == nil, deferredObjectIDs.isSubset(of: Set(byID.keys)),
              Set(directoryCreationReceipts.keys).isSubset(of: Set(byID.keys)),
              deferredObjectIDs.isDisjoint(with: Set(directoryCreationReceipts.keys)),
              deferredObjectIDs.isDisjoint(with: Set(entries.filter(\.localOnly).map(\.objectId))),
              directoryCreationReceipts.allSatisfy({ byID[$0.key]?.isDirectory == true }),
              additionalKnownEntryPaths.allSatisfy({ byID[$0.key]?.isDirectory == true }),
              additionalKnownEntryPaths.values.reduce(0, { $0 + $1.count }) <= 100_000 else { throw failure }
        let children = Dictionary(grouping: snapshot.children, by: \.parentId)
        // Validate a finite rooted directory tree before deriving any physical
        // action. This also rejects a child linked beneath an ordinary file.
        var reachable = Set<String>()
        var pending = [snapshot.root.objectId]
        while let id = pending.popLast() {
            guard reachable.insert(id).inserted, let entry = byID[id] else { throw failure }
            let descendants = children[id] ?? []
            guard entry.isDirectory || descendants.isEmpty else { throw failure }
            pending.append(contentsOf: descendants.map(\.objectId))
        }
        guard reachable.count == entries.count else { throw failure }

        typealias Layout = (entryPath: String, shortened: Bool, encryptedName: String, physicalChild: String, isCollection: Bool)
        var layouts = [String: Layout]()
        var ownedPaths = Set<String>()
        let protectedRoot = try getDirPath(dirId: Data())
        for entry in entries {
            try Task.checkCancellation()
            let parent = dirIdData(from: entry.parentId)
            let layout: Layout
            if entry.isDirectory {
                let identity = dirIdData(from: entry.objectId)
                guard !identity.isEmpty, identity.count <= 64,
                      !identity.contains(0), !identity.contains(10), !identity.contains(13) else {
                    throw StorageError.indeterminateMutation("Directory accepted identity is not a valid format identifier")
                }
                let address = try getDirPath(dirId: identity)
                let resolved = try getDirectoryRemotePath(name: entry.name, parentDirId: parent)
                guard (entry.entryPath == resolved.remotePath || (entry.localOnly && entry.entryPath == entry.objectId)), entry.contentDirectoryPath == address,
                      address != protectedRoot, address != entry.entryPath,
                      address.hasPrefix(base + "/d/"), ownedPaths.insert(address).inserted else {
                    throw StorageError.indeterminateMutation("Directory accepted wrapper or content address is not canonical or unique")
                }
                layout = (resolved.remotePath, resolved.isShortened, resolved.encName, resolved.remotePath, true)
            } else {
                guard entry.contentDirectoryPath == nil else { throw StorageError.indeterminateMutation("Ordinary file has a directory content address") }
                guard entry.localOnly || deferredObjectIDs.contains(entry.objectId) || strongDirectoryDeleteTag(entry.acceptedETag) != nil else {
                    throw StorageError.indeterminateMutation("Directory snapshot ordinary file lacks an accepted strong version")
                }
                let resolved = try getFileRemotePath(name: entry.name, parentDirId: parent)
                guard entry.entryPath == resolved.remotePath else { throw StorageError.indeterminateMutation("Directory snapshot ordinary file is not at its canonical ciphertext address") }
                layout = (resolved.remotePath, resolved.isShortened, resolved.encName,
                          resolved.shortenedDirPath ?? resolved.remotePath, resolved.isShortened)
                if layout.isCollection {
                    guard ownedPaths.insert(layout.entryPath).inserted else { throw failure }
                }
            }
            guard layout.physicalChild != protectedRoot, layout.entryPath.hasPrefix(base + "/d/"),
                  layout.physicalChild.hasPrefix(base + "/d/"),
                  ownedPaths.insert(layout.physicalChild).inserted else { throw failure }
            layouts[entry.objectId] = layout
        }

        // A local-only exclusion has no remote content ownership. Require
        // exact absence of both its independently canonical entry wrapper and
        // (for directories) content address. A same-name cloud item stays
        // unowned and must fail closed rather than be deleted. Children under
        // a local-only directory must themselves be proved local-only.
        for entry in entries where entry.localOnly {
            guard (children[entry.objectId] ?? []).allSatisfy(\.localOnly) else {
                throw StorageError.indeterminateMutation("Local-only directory has remote-owned descendants")
            }
        }
        func proveLocalOnlyAbsence() async throws {
            for entry in entries where entry.localOnly {
                guard let layout = layouts[entry.objectId], try await directoryProofResource(layout.physicalChild) == nil else {
                    throw StorageError.indeterminateMutation("Local-only member has a remote counterpart")
                }
                if let content = entry.contentDirectoryPath, try await directoryProofResource(content) != nil {
                    throw StorageError.indeterminateMutation("Local-only directory has a remote content address")
                }
            }
        }
        try await proveLocalOnlyAbsence()

        // A preaccepted MOVE-out/intermediate link may still be present while
        // its own operation is pending. Only exact durable caller-supplied
        // direct entry paths are tolerated; neither their version nor their
        // content ever becomes part of this deletion's action ownership.
        var knownDeltaPaths = Set<String>()
        for (parentID, paths) in additionalKnownEntryPaths {
            guard let acceptedParent = byID[parentID], acceptedParent.isDirectory,
                  let content = acceptedParent.contentDirectoryPath else { throw failure }
            for path in paths {
                let name = (path as NSString).lastPathComponent
                guard path == content + "/" + name, !ownedPaths.contains(path),
                      name != "dirid.c9r", name != "dir.c9r", name != "contents.c9r",
                      !name.contains("\u{0}"), !name.contains("\\"),
                      knownDeltaPaths.insert(path).inserted else { throw failure }
                if name.hasSuffix(".c9r") {
                    let clearName = try getDecryptedFileName(ciphertextName: name, parentDirId: dirIdData(from: parentID))
                    let canonical = try getFileRemotePath(name: clearName, parentDirId: dirIdData(from: parentID))
                    guard !canonical.isShortened, canonical.remotePath == path else { throw failure }
                } else if name.hasSuffix(".c9s") {
                    let digest = String(name.dropLast(4))
                    let encoded = digest.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                    guard let bytes = Data(base64Encoded: encoded), bytes.count == 20,
                          bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_") == digest else { throw failure }
                } else { throw failure }
            }
        }

        // Exact direct physical membership, including reserved/foreign names.
        // Never use logical Cryptomator enumeration (which suppresses sidecars
        // and may deduplicate equivalent encrypted filenames).
        struct Scope {
            let expected: [String: Bool]
            let required: Set<String>
            let mayBeAbsent: Bool
            let knownDelta: Set<String>
        }
        var scopes = [String: Scope]()
        // The deferred set comes only from the exact, already queued
        // predecessor identities. No version discovered for these members is
        // eligible for a deletion proof before their predecessor receipt.
        var deferredMembers = knownDeltaPaths
        func registerScope(_ path: String, _ expected: [String: Bool],
                           required: Set<String>, mayBeAbsent: Bool, knownDelta: Set<String> = []) throws {
            guard required.isSubset(of: Set(expected.keys)), knownDelta.isDisjoint(with: Set(expected.keys)),
                  scopes.updateValue(Scope(expected: expected, required: required, mayBeAbsent: mayBeAbsent, knownDelta: knownDelta), forKey: path) == nil else { throw failure }
        }
        for entry in entries where !entry.localOnly {
            guard let layout = layouts[entry.objectId] else { throw failure }
            let deferred = deferredObjectIDs.contains(entry.objectId)
            if entry.isDirectory {
                guard let content = entry.contentDirectoryPath else { throw failure }
                let backup = content + "/dirid.c9r"
                let pointer = entry.entryPath + "/dir.c9r"
                var expectedContents = [backup: false]
                var requiredContents: Set<String> = deferred ? [] : [backup]
                if deferred { deferredMembers.insert(backup); deferredMembers.insert(pointer) }
                for child in (children[entry.objectId] ?? []) where !child.localOnly {
                    guard let resolved = layouts[child.objectId],
                          (resolved.physicalChild as NSString).deletingLastPathComponent == content,
                          expectedContents.updateValue(resolved.isCollection, forKey: resolved.physicalChild) == nil else { throw failure }
                    if !deferredObjectIDs.contains(child.objectId) { requiredContents.insert(resolved.physicalChild) }
                }
                try registerScope(content, expectedContents, required: requiredContents,
                                  mayBeAbsent: deferred && requiredContents.isEmpty,
                                  knownDelta: additionalKnownEntryPaths[entry.objectId] ?? [])
                var expectedWrapper = [pointer: false]
                if layout.shortened {
                    let sidecar = entry.entryPath + "/name.c9s"
                    expectedWrapper[sidecar] = false
                    if deferred { deferredMembers.insert(sidecar) }
                }
                try registerScope(entry.entryPath, expectedWrapper,
                    required: deferred ? [] : Set(expectedWrapper.keys), mayBeAbsent: deferred)
            } else {
                if deferred { deferredMembers.insert(layout.entryPath) }
                if layout.shortened {
                    let sidecar = layout.physicalChild + "/name.c9s"
                    let expected = [layout.entryPath: false, sidecar: false]
                    if deferred { deferredMembers.insert(sidecar) }
                    try registerScope(layout.physicalChild, expected,
                        required: deferred ? [] : Set(expected.keys), mayBeAbsent: deferred)
                }
            }
        }

        func normalizedPath(_ resource: StorageResource) -> String { directoryProofNormalizedPath(resource) }
        func matchingResource(_ resource: StorageResource, path: String, isCollection: Bool) -> Bool {
            directoryProofMatches(resource, path: path, isCollection: isCollection)
        }
        func readScope(_ path: String, scope: Scope) async throws -> [String: StorageResource] {
            try Task.checkCancellation()
            guard let collection = try await directoryProofResource(path) else {
                // Only an authoritative absent resource may satisfy a
                // deferred collection with no required settled descendants.
                guard scope.mayBeAbsent, scope.required.isEmpty else {
                    throw StorageError.indeterminateMutation("Directory physical collection is absent despite accepted members")
                }
                return [:]
            }
            guard matchingResource(collection, path: path, isCollection: true) else { throw failure }
            let listed = try await storage.listDirectoryPhysicalMetadata(path: path)
            var observed = [String: StorageResource]()
            for member in listed {
                let key = normalizedPath(member)
                // .c9s is always a collection; .c9r can be an ordinary
                // file or a directory entry wrapper. Merely tolerate this
                // exact member and never descend into or mutate it.
                let kind = scope.expected[key] ?? (scope.knownDelta.contains(key)
                    ? (key.hasSuffix(".c9s") ? true : member.isDirectory) : nil)
                guard let kind else { throw StorageError.indeterminateMutation("Directory physical collection contains an unowned member") }
                guard matchingResource(member, path: key, isCollection: kind),
                      observed.updateValue(member, forKey: key) == nil else {
                    throw StorageError.indeterminateMutation("Directory physical member type or listing identity differs")
                }
            }
            guard scope.required.isSubset(of: Set(observed.keys)) else {
                throw StorageError.indeterminateMutation("Directory physical collection is missing accepted members")
            }
            return observed
        }
        var initial = [String: StorageResource]()
        for path in scopes.keys.sorted() {
            guard let expected = scopes[path] else { throw failure }
            let observed = try await readScope(path, scope: expected)
            for (key, resource) in observed {
                guard initial.updateValue(resource, forKey: key) == nil else { throw failure }
            }
        }

        // Strong tags from the physical listing are a useful fast path. Native
        // metadata-only drivers may omit them; then exact resource proof is
        // mandatory (these drivers may have to hash the actual file).
        func exactMember(_ path: String, accepted: String? = nil) async throws -> (StorageResource, String) {
            guard let listed = initial[path], !listed.isDirectory else { throw failure }
            let listedTag = strongDirectoryDeleteTag(listed.etag)
            let member: StorageResource
            if accepted != nil, listedTag != nil { member = listed }
            else {
                guard let resource = try await storage.currentResource(path: path),
                      matchingResource(resource, path: path, isCollection: false),
                      resource.contentLength == listed.contentLength else { throw failure }
                member = resource
            }
            guard let revision = strongDirectoryDeleteTag(member.etag),
                  listedTag == nil || listedTag == revision,
                  accepted == nil || accepted == revision else {
                throw StorageError.indeterminateMutation("Directory physical member strong revision differs from accepted version")
            }
            return (member, revision)
        }

        func readPinnedSmallObject(_ path: String, maximum: Int64, decrypted: Bool = false,
                                   allowEmptyPlaintext: Bool = false) async throws -> (Data, String) {
            let (resource, revision) = try await exactMember(path)
            let bytes = try await readPinnedDirectoryProofObject(path: path, resource: resource, revision: revision,
                                                                   maximum: maximum, decrypted: decrypted,
                                                                   allowEmptyPlaintext: allowEmptyPlaintext)
            return (bytes, revision)
        }

        let parent = (base as NSString).deletingLastPathComponent
        let transactionRoot = (parent == "/" ? "" : parent) + "/.clouddrive-transactions/" + ContentRevision.digest(base)
        func emptyCollection(_ path: String, role: String) async throws -> AcceptedDirectoryPhysicalDeleteAction {
            // The unique preallocated journal ID and exact path are length
            // framed; each collection gets an independent stable external stage.
            let framed = "\(operationId.utf8.count):\(operationId)\(path.utf8.count):\(path)"
            let stage = transactionRoot + "/directory-delete-" + ContentRevision.digest(framed)
            let unused = storage.externalCleanupStageUnused
            guard try await storage.isExternalCleanupStageClear(path: stage, knownUnusedByAcceptedDriver: unused) else {
                throw StorageError.indeterminateMutation("Directory deletion staging ownership is not clear")
            }
            return AcceptedDirectoryPhysicalDeleteAction(kind: .emptyCollection, path: path, stagePath: stage,
                                                         externalStageUnused: unused, role: role)
        }
        func memberAction(_ path: String, _ revision: String, role: String) -> AcceptedDirectoryPhysicalDeleteAction {
            AcceptedDirectoryPhysicalDeleteAction(kind: .member, path: path, etag: revision, role: role)
        }

        var proofs = [AcceptedDirectoryPhysicalDeleteProof]()
        var revisions = [String: String]()
        for entry in entries {
            try Task.checkCancellation()
            guard let layout = layouts[entry.objectId] else { throw failure }
            if deferredObjectIDs.contains(entry.objectId) { continue }
            if entry.localOnly {
                // Immutable zero-action absence proof. It must never authorize
                // a DELETE to a placeholder or newly appeared ciphertext.
                proofs.append(AcceptedDirectoryPhysicalDeleteProof(objectId: entry.objectId, stableId: entry.stableId, actions: []))
                continue
            }
            var actions = [AcceptedDirectoryPhysicalDeleteAction]()
            if entry.isDirectory {
                guard let content = entry.contentDirectoryPath else { throw failure }
                let expectedID = dirIdData(from: entry.objectId)
                let pointerPath = layout.entryPath + "/dir.c9r"
                let backupPath = content + "/dirid.c9r"
                let pointer = try await readPinnedSmallObject(pointerPath, maximum: 64)
                var rawPointer = pointer.0
                // Legacy dir.c9r pointers may end in CR/LF. Never trim a
                // leading character (or any whitespace within the identity).
                while let byte = rawPointer.last, byte == 10 || byte == 13 { rawPointer.removeLast() }
                guard rawPointer == expectedID else { throw StorageError.indeterminateMutation("Directory pointer identity differs from accepted UUID") }
                // Historical CloudDrive creates encrypted parentDirId into
                // dirid.c9r rather than the directory's own ID (root parent
                // yields an authenticated header-only backup). For opted-in
                // deletion only, the pinned exact pointer, deterministic
                // content location and complete membership prove ownership.
                // Recognize precisely the recorded historical parent bytes;
                // an unrelated UUID, corrupt ciphertext, weak tag or existing
                // creation receipt still fails closed. No remote repair.
                let creationReceipt = directoryCreationReceipts[entry.objectId]
                let legacyPlaceholderAllowed = allowAuthenticatedLegacyParentBackup && creationReceipt == nil && !strictBackupOwners.contains(entry.objectId)
                let backup = try await readPinnedSmallObject(backupPath, maximum: 8192, decrypted: true,
                                                              allowEmptyPlaintext: legacyPlaceholderAllowed)
                let legitimateParents = Set([entry.parentId]).union(confirmedHistoricalLegacyParents[entry.objectId] ?? [])
                let legacyParentMatches = legitimateParents.contains { dirIdData(from: $0) == backup.0 }
                guard backup.0 == expectedID || (legacyPlaceholderAllowed && legacyParentMatches) else {
                    throw StorageError.indeterminateMutation("Authenticated directory backup differs from accepted UUID and proven legacy parent (empty=\(backup.0.isEmpty), knownHistoricalParents=\(confirmedHistoricalLegacyParents[entry.objectId]?.count ?? 0), strictModernReceipt=\(strictBackupOwners.contains(entry.objectId) || creationReceipt != nil))")
                }
                if let receipt = creationReceipt {
                    guard receipt.directoryId == entry.objectId, receipt.name == entry.name,
                          receipt.parentId == entry.parentId, receipt.entryPath == entry.entryPath,
                          receipt.contentDirectoryPath == content,
                          strongDirectoryDeleteTag(receipt.pointerETag) == pointer.1,
                          strongDirectoryDeleteTag(receipt.backupETag) == backup.1,
                          layout.shortened == (receipt.nameETag != nil) else { throw failure }
                }
                actions.append(memberAction(backupPath, backup.1, role: "directoryId"))
                actions.append(try await emptyCollection(content, role: "contentDirectory"))
                actions.append(memberAction(pointerPath, pointer.1, role: "directoryPointer"))
                if layout.shortened {
                    let namePath = layout.entryPath + "/name.c9s"
                    let sidecar = try await readPinnedSmallObject(namePath, maximum: 8192)
                    guard sidecar.0 == Data(layout.encryptedName.utf8),
                          creationReceipt == nil || strongDirectoryDeleteTag(creationReceipt?.nameETag) == sidecar.1 else { throw failure }
                    actions.append(memberAction(namePath, sidecar.1, role: "nameSidecar"))
                }
                actions.append(try await emptyCollection(layout.entryPath, role: "entryWrapper"))
            } else {
                guard let accepted = strongDirectoryDeleteTag(entry.acceptedETag) else { throw failure }
                let (_, revision) = try await exactMember(layout.entryPath, accepted: accepted)
                actions.append(memberAction(layout.entryPath, revision, role: "file"))
                if layout.shortened {
                    let namePath = layout.physicalChild + "/name.c9s"
                    let sidecar = try await readPinnedSmallObject(namePath, maximum: 8192)
                    guard sidecar.0 == Data(layout.encryptedName.utf8) else { throw failure }
                    actions.append(memberAction(namePath, sidecar.1, role: "nameSidecar"))
                    actions.append(try await emptyCollection(layout.physicalChild, role: "shortenedWrapper"))
                }
            }
            for action in actions where action.kind == .member {
                guard let revision = action.etag, revisions.updateValue(revision, forKey: action.path) == nil else { throw failure }
            }
            proofs.append(AcceptedDirectoryPhysicalDeleteProof(objectId: entry.objectId, stableId: entry.stableId, actions: actions))
        }

        // Re-list exact physical membership after the slow sidecar reads. This
        // catches insertion/removal during capture. A remote tree is not a
        // distributed transaction; the executing journal still rechecks each
        // accepted revision and requires safe nonrecursive collection cleanup.
        for path in scopes.keys.sorted() {
            guard let expected = scopes[path] else { throw failure }
            let observed = try await readScope(path, scope: expected)
            for (key, resource) in observed where !resource.isDirectory {
                if deferredMembers.contains(key) { continue }
                guard let before = initial[key], before.contentLength == resource.contentLength,
                      let accepted = revisions[key] else {
                    throw StorageError.indeterminateMutation("Directory physical membership changed during final proof")
                }
                if let tag = strongDirectoryDeleteTag(resource.etag), tag != accepted {
                    throw StorageError.indeterminateMutation("Directory physical member revision changed during final proof")
                }
                // If a metadata-only driver has no tag here, do not hash a
                // potentially huge file again: the exact captured revision is
                // verified once above and again at conditional execution.
            }
        }
        try await proveLocalOnlyAbsence()
        try Task.checkCancellation()
        return proofs
    }

    /// Read-only post-create receipt: prove the exact created UUID's pointer,
    /// authenticated directory ID backup and deterministic shortened sidecar.
    /// Missing or partially committed members are never acknowledged as success.
    func captureDirectoryCreationPhysicalReceipt(name: String, parentDirectoryId: String,
                                                 directoryId: String) async throws -> DirectoryCreationPhysicalReceipt {
        let failure = StorageError.indeterminateMutation("Directory creation physical receipt is incomplete or changed")
        let storage = managedMoveProofStorage
        let expectedID = dirIdData(from: directoryId)
        guard storage.requiresETagForUpdate, directoryId != parentDirectoryId, !parentDirectoryId.isEmpty,
              !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\u{0}"),
              !expectedID.isEmpty, expectedID.count <= 64, !expectedID.contains(0), !expectedID.contains(10), !expectedID.contains(13) else { throw failure }
        let entry = try getDirectoryRemotePath(name: name, parentDirId: dirIdData(from: parentDirectoryId))
        let content = try getDirPath(dirId: expectedID)
        guard content != (try getDirPath(dirId: Data())), content != entry.remotePath else { throw failure }
        let pointerPath = entry.remotePath + "/dir.c9r"
        let backupPath = content + "/dirid.c9r"
        let namePath = entry.remotePath + "/name.c9s"
        func listing(_ path: String) async throws -> [String: StorageResource] {
            guard let parent = try await directoryProofResource(path),
                  directoryProofMatches(parent, path: path, isCollection: true) else { throw failure }
            let values = try await storage.listDirectoryPhysicalMetadata(path: path)
            var result = [String: StorageResource]()
            for value in values {
                let key = directoryProofNormalizedPath(value)
                guard (key as NSString).deletingLastPathComponent == path,
                      directoryProofMatches(value, path: key, isCollection: value.isDirectory),
                      result.updateValue(value, forKey: key) == nil else { throw failure }
            }
            return result
        }
        let expectedWrapper = Set(entry.isShortened ? [pointerPath, namePath] : [pointerPath])
        let initialWrapper = try await listing(entry.remotePath)
        guard Set(initialWrapper.keys) == expectedWrapper, initialWrapper.values.allSatisfy({ !$0.isDirectory }) else { throw failure }
        let initialContent = try await listing(content)
        let listedBackup = initialContent[backupPath]
        func pinned(_ path: String, listed: StorageResource, maximum: Int64, decrypted: Bool = false) async throws -> (Data, String) {
            guard let current = try await directoryProofResource(path),
                  directoryProofMatches(current, path: path, isCollection: false),
                  current.contentLength == listed.contentLength, let tag = strongDirectoryDeleteTag(current.etag),
                  strongDirectoryDeleteTag(listed.etag) == nil || strongDirectoryDeleteTag(listed.etag) == tag else { throw failure }
            let bytes = try await readPinnedDirectoryProofObject(path: path, resource: current, revision: tag, maximum: maximum, decrypted: decrypted)
            return (bytes, tag)
        }
        guard let listedPointer = initialWrapper[pointerPath] else { throw failure }
        let pointer = try await pinned(pointerPath, listed: listedPointer, maximum: 64)
        var pointerBytes = pointer.0
        while let byte = pointerBytes.last, byte == 10 || byte == 13 { pointerBytes.removeLast() }
        guard pointerBytes == expectedID else { throw failure }
        var nameTag: String?
        if entry.isShortened {
            guard let listedName = initialWrapper[namePath] else { throw failure }
            let sidecar = try await pinned(namePath, listed: listedName, maximum: 8192)
            guard sidecar.0 == Data(entry.encName.utf8) else { throw failure }
            nameTag = sidecar.1
        }
        func requireSameWrapper() async throws {
            let finalWrapper = try await listing(entry.remotePath)
            guard Set(finalWrapper.keys) == expectedWrapper, finalWrapper.values.allSatisfy({ !$0.isDirectory }),
                  let finalPointer = try await directoryProofResource(pointerPath),
                  directoryProofMatches(finalPointer, path: pointerPath, isCollection: false),
                  strongDirectoryDeleteTag(finalPointer.etag) == pointer.1 else { throw failure }
            if let nameTag {
                guard let finalName = try await directoryProofResource(namePath),
                      directoryProofMatches(finalName, path: namePath, isCollection: false),
                      strongDirectoryDeleteTag(finalName.etag) == nameTag else { throw failure }
            }
        }
        // Missing backup recovery is narrowly distinguishable from every
        // other proof fault. Do not turn a changing object, wrong backup bytes,
        // auth failure, ambiguous listing or hidden wrapper into missing.
        guard let listedBackup else {
            try await requireSameWrapper()
            let repeatedContent = try await listing(content)
            guard repeatedContent[backupPath] == nil,
                  try await directoryProofResource(backupPath) == nil else { throw failure }
            throw VerifiedDirectoryCreationBackupMissing(directoryId: directoryId, name: name, parentId: parentDirectoryId,
                entryPath: entry.remotePath, contentPath: content, pointerETag: pointer.1, nameETag: nameTag)
        }
        guard !listedBackup.isDirectory else { throw failure }
        let backup = try await pinned(backupPath, listed: listedBackup, maximum: 8192, decrypted: true)
        guard backup.0 == expectedID else { throw failure }
        try await requireSameWrapper()
        guard let finalBackup = try await directoryProofResource(backupPath),
              directoryProofMatches(finalBackup, path: backupPath, isCollection: false),
              strongDirectoryDeleteTag(finalBackup.etag) == backup.1 else { throw failure }
        return DirectoryCreationPhysicalReceipt(directoryId: directoryId, name: name, parentId: parentDirectoryId,
            entryPath: entry.remotePath, contentDirectoryPath: content, pointerETag: pointer.1, backupETag: backup.1, nameETag: nameTag)
    }

    /// Explicit create-worker recovery. The strict capture above is still
    /// read-only. Only its typed, authoritative absence can authorize a
    /// single create-if-absent encrypted backup for the proven original UUID.
    func completeDirectoryCreationPhysicalReceipt(name: String, parentDirectoryId: String,
                                                   directoryId: String) async throws -> DirectoryCreationPhysicalReceipt {
        do {
            return try await captureDirectoryCreationPhysicalReceipt(name: name, parentDirectoryId: parentDirectoryId, directoryId: directoryId)
        } catch let missing as VerifiedDirectoryCreationBackupMissing {
            return try await repairDirectoryCreationBackup(missing)
        }
    }

    func repairDirectoryCreationBackupIfMissing(name: String, parentDirectoryId: String,
                                                directoryId: String) async throws {
        _ = try await completeDirectoryCreationPhysicalReceipt(name: name, parentDirectoryId: parentDirectoryId, directoryId: directoryId)
    }

    private func repairDirectoryCreationBackup(_ missing: VerifiedDirectoryCreationBackupMissing) async throws -> DirectoryCreationPhysicalReceipt {
        let failure = StorageError.indeterminateMutation("Original directory identity changed during backup recovery")
        let storage = managedMoveProofStorage

        func capture() async throws -> DirectoryCreationPhysicalReceipt {
            try await captureDirectoryCreationPhysicalReceipt(name: missing.name, parentDirectoryId: missing.parentId, directoryId: missing.directoryId)
        }
        func checkOwner(_ receipt: DirectoryCreationPhysicalReceipt) throws {
            guard receipt.directoryId == missing.directoryId, receipt.name == missing.name, receipt.parentId == missing.parentId,
                  receipt.entryPath == missing.entryPath, receipt.contentDirectoryPath == missing.contentPath,
                  receipt.pointerETag == missing.pointerETag, receipt.nameETag == missing.nameETag else { throw failure }
        }
        func stillMissing() async throws -> Bool {
            do {
                let receipt = try await capture()
                try checkOwner(receipt)
                return false
            } catch let current as VerifiedDirectoryCreationBackupMissing {
                guard current == missing else { throw failure }
                return true
            }
        }
        if try await !stillMissing() {
            let receipt = try await capture()
            try checkOwner(receipt)
            return receipt
        }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("cd-dir-backup-repair-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try await encryptDirectoryCreationBackup(identity: dirIdData(from: missing.directoryId), to: temporary)
        try Task.checkCancellation()
        if try await !stillMissing() {
            let receipt = try await capture()
            try checkOwner(receipt)
            return receipt
        }
        let path = missing.contentPath + "/dirid.c9r"
        do {
            // Competing publication is never overwritten. Any lack of an
            // acknowledgement is resolved by a new strict read-only receipt.
            _ = try await storage.uploadFile(localURL: temporary, to: path, mode: .createIfAbsent, progress: { _ in })
        } catch {
            try Task.checkCancellation()
            let original = error
            do {
                let receipt = try await capture()
                try checkOwner(receipt)
                return receipt
            } catch {
                throw original
            }
        }
        try Task.checkCancellation()
        let receipt = try await capture()
        try checkOwner(receipt)
        return receipt
    }

    private func directoryProofNormalizedPath(_ resource: StorageResource) -> String {
        resource.isDirectory && resource.path.hasSuffix("/") ? String(resource.path.dropLast()) : resource.path
    }
    private func directoryProofMatches(_ resource: StorageResource, path: String, isCollection: Bool) -> Bool {
        directoryProofNormalizedPath(resource) == path && resource.displayName == (path as NSString).lastPathComponent
            && resource.isDirectory == isCollection && resource.contentLength >= 0
    }
    private func directoryProofResource(_ path: String) async throws -> StorageResource? {
        do { return try await managedMoveProofStorage.currentResource(path: path) }
        catch StorageError.notFound { return nil }
        catch StorageError.serverError(let code, _) where code == 404 { return nil }
    }
    private func readPinnedDirectoryProofObject(path: String, resource: StorageResource, revision: String,
                                                maximum: Int64, decrypted: Bool,
                                                allowEmptyPlaintext: Bool = false) async throws -> Data {
        let failure = StorageError.indeterminateMutation("Directory physical member revision is incomplete or changed")
        let storage = managedMoveProofStorage
        guard resource.contentLength > 0, resource.contentLength <= maximum else { throw failure }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("cd-dir-proof-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let delivered: String?
        if decrypted {
            delivered = try await downloadFile(remotePath: path, to: temp, expectedETag: revision,
                                                maximumCiphertextBytes: resource.contentLength)
        } else {
            delivered = try await storage.downloadFile(path: path, to: temp, expectedETag: revision,
                maximumBytes: resource.contentLength) { _ in }
        }
        guard strongDirectoryDeleteTag(delivered) == revision else { throw failure }
        let bytes = try Data(contentsOf: temp)
        let exactEmptyBackup = allowEmptyPlaintext && decrypted && bytes.isEmpty &&
            resource.contentLength == directoryProofCipherHeaderSize
        guard (!bytes.isEmpty || exactEmptyBackup), Int64(bytes.count) <= maximum,
              decrypted || Int64(bytes.count) == resource.contentLength,
              let latest = try await directoryProofResource(path),
              directoryProofMatches(latest, path: path, isCollection: false),
              latest.contentLength == resource.contentLength,
              strongDirectoryDeleteTag(latest.etag) == revision else { throw failure }
        return bytes
    }

    private func strongDirectoryDeleteTag(_ raw: String?) -> String? {
        guard raw != "*", let canonical = ContentRevision.canonicalStrongETag(raw),
              canonical != "\"*\"" else { return nil }
        return canonical
    }
}
