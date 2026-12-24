import Foundation
import FileProvider
import CloudDrivePersistence
import CloudDriveSupport
@testable import CloudDriveCore
@testable import CloudDriveSystem

private enum StableIdentifierFailClosedFailure: Error {
    case assertion(String)
}

/// 稳定外部标识只能由持久映射发布；通知容器也必须走同一 vault 的解析器。
func runStableIdentifierFailClosedRegressionTests() throws {
    func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw StableIdentifierFailClosedFailure.assertion(message) }
    }

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("stable-identifier-fail-closed-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let vaultId = "stable-identifier-\(UUID().uuidString)"
    let suffix = UUID().uuidString
    let stableParent = "/stable-parent-\(suffix)"
    let internalParent = "/internal-parent-\(suffix)"
    let stableOldParent = "/stable-old-parent-\(suffix)"
    let internalOldParent = "/internal-old-parent-\(suffix)"
    let database = VFSDatabase(vaultId: vaultId, directory: root)
    try database.initialize(vaultId: vaultId, basePath: "/")

    func registerRename(stableId: String, internalId: String) throws {
        try database.insertDirectory(id: stableId, name: String(stableId.dropFirst()), parentId: "ROOT",
                                     encryptedId: stableId, remotePath: stableId)
        try database.insertDirectory(id: internalId, name: String(internalId.dropFirst()), parentId: "ROOT",
                                     encryptedId: internalId, remotePath: internalId)
        try database.recordItemAlias(from: stableId, to: internalId, discardTargetIdentity: true)
        try require(try database.stableItemIdentifier(for: internalId) == stableId,
                    "Fixture must establish a persistent internal-to-stable mapping")
    }
    try registerRename(stableId: stableParent, internalId: internalParent)
    try registerRename(stableId: stableOldParent, internalId: internalOldParent)

    let sync = FileProviderSync.shared
    var vfs: VirtualFileSystem? = VirtualFileSystem(vaultId: vaultId)
    vfs?.database = database

    // VFS init 注册的实际 vault resolver 必须同时转换当前父目录与 move 旧父目录。
    let mapped = sync.enumeratorContainers(forVaultId: vaultId,
                                           parentId: internalParent,
                                           oldParentId: internalOldParent)
    try require(Set(mapped) == [.rootContainer, .workingSet,
                                NSFileProviderItemIdentifier(stableParent),
                                NSFileProviderItemIdentifier(stableOldParent)] && mapped.count == 4,
                "Vault resolver must map both parentId and oldParentId to persistent stable identifiers")
    try require(!mapped.contains(NSFileProviderItemIdentifier(internalParent))
                && !mapped.contains(NSFileProviderItemIdentifier(internalOldParent)),
                "Enumerator signaling must never publish the internal parent keys")

    let unregistered = sync.enumeratorContainers(forVaultId: "unregistered-\(UUID().uuidString)",
                                                 parentId: internalParent,
                                                 oldParentId: internalOldParent)
    try require(unregistered == [.rootContainer, .workingSet],
                "A vault without a resolver must fail closed to root and workingSet")

    // move 的新旧父容器必须整组解析成功；不能只刷新其中一侧。
    let currentParentFailure = FileProviderSync.enumeratorContainers(
        parentId: "current", oldParentId: "old",
        stableItemIdentifier: { id in
            if id == "current" { throw StableIdentifierFailClosedFailure.assertion("current parent failure") }
            return "stable-old"
        })
    try require(currentParentFailure == [.rootContainer, .workingSet],
                "A current-parent failure must suppress an otherwise valid old-parent nested container")
    let oldParentFailure = FileProviderSync.enumeratorContainers(
        parentId: "current", oldParentId: "old",
        stableItemIdentifier: { id in
            if id == "old" { throw StableIdentifierFailClosedFailure.assertion("old parent failure") }
            return "stable-current"
        })
    try require(oldParentFailure == [.rootContainer, .workingSet],
                "An old-parent failure must suppress an otherwise valid current-parent nested container")
    let emptyMapping = FileProviderSync.enumeratorContainers(
        parentId: "current", oldParentId: nil,
        stableItemIdentifier: { _ in "" })
    try require(emptyMapping == [.rootContainer, .workingSet],
                "An empty stable identifier must fail closed instead of publishing an empty container")

    // Large directory members are looked up by both unique keys, never by
    // walking the entire table per member. Include reuse of a current key
    // that shadows its retired stable ID; old Finder references must fail closed.
    let repo=ItemAliasRepository(connection:database.connection)
    let prefix="large-identity-"+UUID().uuidString+"-"
    let start=Date()
    try database.connection.withTransaction {
        for i in 0..<10_000 {
            let key=prefix+String(i)
            try require(try repo.registerItemIdentity(for:key,forceNew:false)==key,"Large identity registration must retain its exact key")
        }
    }
    let registeredAt=Date()
    for i in 0..<10_000 {
        let key=prefix+String(i)
        try require(try repo.stableIdentifier(for:key)==key && (try repo.resolve(key))==key,"Indexed large-member identity must round-trip")
    }
    let finished=Date()
    let reused=prefix+"5000"
    let newStable=try repo.registerItemIdentity(for:reused,forceNew:true)
    try require(newStable != reused && (try repo.stableIdentifier(for:reused))==newStable && (try repo.resolve(newStable))==reused,"Reused current key must expose the new owner")
    do { _ = try repo.resolve(reused);throw StableIdentifierFailClosedFailure.assertion("Retired old stable ID resolved to reused key") }
    catch ItemIdentityError.retired {}
    print("LARGE IDENTITY PASS 10000 register=\(registeredAt.timeIntervalSince(start))s lookup=\(finished.timeIntervalSince(registeredAt))s with exact reuse guard")

    // 即使内存别名存在，持久库读取错误也不能退回内存值或原始内部键。
    ItemAliasStore.shared.recordAlias(from: stableParent, to: internalParent)
    defer { ItemAliasStore.shared.removeAlias(for: stableParent) }
    try database.connection.execute(sql: """
    DROP TABLE item_identities;
    CREATE VIEW item_identities AS SELECT 1 AS deliberately_broken_identity_row;
    """)

    var leakedIdentifier: String?
    if let vfs {
        do {
            leakedIdentifier = try vfs.stableItemIdentifier(for: internalParent)
        } catch {
            // Expected: the database error is authoritative and must propagate.
        }
    }
    try require(leakedIdentifier == nil,
                "stableItemIdentifier must throw on DB failure instead of returning ItemAliasStore/raw fallback: \(leakedIdentifier ?? "<nil>")")

    let failedMapping = sync.enumeratorContainers(forVaultId: vaultId,
                                                  parentId: internalParent,
                                                  oldParentId: internalOldParent)
    try require(failedMapping == [.rootContainer, .workingSet],
                "Resolver DB failures must suppress nested containers while retaining root and workingSet")
    try require(!failedMapping.contains(NSFileProviderItemIdentifier(internalParent))
                && !failedMapping.contains(NSFileProviderItemIdentifier(internalOldParent)),
                "DB failure must not leak raw parent/oldParent internal keys")

    // deinit 清理注册；弱引用闭包不得让 VFS 被 FileProviderSync 持有。
    vfs = nil
    let afterDestruction = sync.enumeratorContainers(forVaultId: vaultId,
                                                     parentId: internalParent,
                                                     oldParentId: internalOldParent)
    try require(afterDestruction == [.rootContainer, .workingSet],
                "VFS destruction must unregister its vault resolver without a retain cycle")
    database.close()
    print("✅ Stable identifier fail-closed: DB errors, memory aliases, parent/oldParent mapping and VFS cleanup passed")
}
