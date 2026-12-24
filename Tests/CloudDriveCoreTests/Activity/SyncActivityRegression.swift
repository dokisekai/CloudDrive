import Foundation
import CloudDriveContracts
import CloudDriveSync
import CloudDrivePersistence

func runSyncActivityRegressionTests() throws {
    let provider = SyncActivitySnapshotProvider(maxCompletedHistory: 3)
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    let uploadRunning = SyncQueueItem(
        id: "q-upload",
        operation: .encryptedUpload(fileId: "f1", fileName: "report.pdf", parentId: "ROOT", localPath: "/tmp/a", vaultId: "v1"),
        createdAt: now.addingTimeInterval(-10),
        startedAt: now.addingTimeInterval(-5),
        acceptedSize: 1000
    )
    let downloadQueued = SyncQueueItem(
        id: "q-download",
        operation: .download(fileId: "f2", remotePath: "/dir/demo.mov", localPath: "/tmp/b"),
        createdAt: now.addingTimeInterval(-8)
    )
    let deleteRetry = SyncQueueItem(
        id: "q-delete",
        operation: .deleteItem(fileId: "f3", remotePath: "/old.zip", isDirectory: false, directoryId: nil, vaultId: "v1"),
        createdAt: now.addingTimeInterval(-20),
        retryCount: 2,
        lastError: "503 Service Unavailable",
        nextAttemptAt: now.addingTimeInterval(15)
    )
    let moveFailed = SyncQueueItem(
        id: "q-move",
        operation: .move(itemId: "f4", sourceRemotePath: "/a.txt", targetRemotePath: "/b.txt"),
        createdAt: now.addingTimeInterval(-30),
        lastError: "401 Unauthorized",
        isAuthFailure: true
    )
    let mkdirQueued = SyncQueueItem(
        id: "q-mkdir",
        operation: .encryptedCreateDirectory(directoryId: "d1", name: "Projects", parentId: "ROOT", remotePath: "/d/XX", vaultId: "v1"),
        createdAt: now.addingTimeInterval(-4)
    )

    let conflictMeta = FileMetadata(
        fileId: "f5",
        name: "notes.md",
        parentId: "ROOT",
        isDirectory: false,
        syncStatus: .conflict,
        remotePath: "/notes.md",
        localModifiedAt: now.addingTimeInterval(-2)
    )

    // 写入 4 条完成记录，验证上限 3 的环形缓冲裁剪
    for i in 1...4 {
        provider.recordCompleted(
            SyncActivityItem(
                id: "done-\(i)",
                vaultId: "v1",
                vaultName: "工作保险库",
                fileId: "done-\(i)",
                displayName: "file\(i).txt",
                relativePath: "/file\(i).txt",
                kind: .upload,
                phase: .completed,
                updatedAt: now.addingTimeInterval(TimeInterval(-100 + i))
            )
        )
    }

    let snapshot = provider.buildSnapshot(
        vaultId: "v1",
        vaultName: "工作保险库",
        queueItems: [uploadRunning, downloadQueued, deleteRetry, moveFailed, mkdirQueued],
        metadataByFileId: ["f5": conflictMeta],
        activeProgressByFileId: ["f1": SyncActivityTransferProgress(progress: 0.78, completedBytes: 780, totalBytes: 1000)],
        now: now
    )

    precondition(snapshot.summary.runningCount == 1, "runningCount should be 1")
    precondition(snapshot.summary.conflictCount == 1, "conflictCount should be 1")
    precondition(snapshot.summary.failedCount == 1, "failedCount should be 1")
    precondition(snapshot.summary.retryWaitCount == 1, "retryWaitCount should be 1")
    precondition(snapshot.summary.queuedCount == 2, "queuedCount should be 2")
    precondition(snapshot.summary.completedRecentCount == 3, "completed ring buffer should cap at 3")
    precondition(snapshot.summary.badgeCount == 6, "badgeCount should sum non-completed counts")
    precondition(snapshot.summary.hasAttentionItems == true, "hasAttentionItems should be true")

    // 验证排序优先级：running -> conflict -> failed -> retryWait -> queued -> completed
    let phases = snapshot.items.map(\.phase)
    precondition(phases == [.running, .conflict, .failed, .retryWait, .queued, .queued, .completed, .completed, .completed],
                 "Unexpected phase ordering: \(phases)")

    // 验证上传进度与展示名映射
    guard let runningItem = snapshot.items.first else {
        preconditionFailure("Expected first item")
    }
    precondition(runningItem.kind == .upload && runningItem.displayName == "report.pdf")
    precondition(runningItem.progress == 0.78 && runningItem.completedBytes == 780 && runningItem.totalBytes == 1000)

    // 验证鉴权失败不可直接点重试
    let authItem = snapshot.items.first { $0.id == "q-move" }
    precondition(authItem?.isAuthFailure == true && authItem?.canRetry == false)

    // 验证退避等待项可立即重试
    let retryItem = snapshot.items.first { $0.id == "q-delete" }
    precondition(retryItem?.kind == .delete && retryItem?.canRetry == true && retryItem?.retryCount == 2)

    try runTransferRootGroupingRegression()
    print("✅ SyncActivity regression tests passed")
}


// The real schema/trigger produces the same accepted edges as a Finder create.
// The grouping reader must not touch or claim any of the fixture operations.
func runTransferRootGroupingRegression() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("transfer-root-regression-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let db = SQLiteConnection(dbPath: folder.appendingPathComponent("sync.db"))
    try SyncDatabaseSchema.ensure(on: db)
    func add(_ id: String, parent: String?, name: String, directory: Bool, bytes: Int64, at time: Int, vault: String = "v1") throws {
        let parentSQL = parent.map { "'\($0)'" } ?? "NULL"
        let kind = directory ? "createDir" : "createFile"
        let stable = "stable-" + id
        try db.execute(sql: """
            INSERT INTO sync_items(vault_id,object_id,parent_id,name,is_directory,size,remote_path,local_modified_at,sync_status,created_at,updated_at)
            VALUES('\(vault)','\(id)',\(parentSQL),'\(name)',\(directory ? 1 : 0),\(bytes),'/cipher/\(id)',\(time),'pendingUpload',\(time),\(time));
            INSERT INTO sync_operations_wal(operation_id,vault_id,object_id,parent_id,operation_type,generation,payload_size,target_path,phase,created_at,updated_at,source_stable_id)
            VALUES('w-\(vault)-\(id)','\(vault)','\(id)',\(parentSQL),'\(kind)','g-\(vault)-\(id)',\(bytes),'/cipher/\(id)','committed',\(time),\(time),'\(stable)');
            UPDATE sync_namespace_acceptances SET legacy_item_id='q-\(id)' WHERE operation_id='w-\(vault)-\(id)';
            """)
        if directory {
            try db.execute(sql: """
                INSERT INTO sync_namespace_directory_creates(operation_id,legacy_item_id,vault_id,object_id,stable_id,acceptance_id,generation_id,target_path,intent_json)
                VALUES('w-\(vault)-\(id)','q-\(id)','\(vault)','\(id)','\(stable)','a-\(vault)-\(id)','g-\(vault)-\(id)','/cipher/\(id)','{"name":"\(name)"}');
                """)
        } else {
            try db.execute(sql: """
                INSERT INTO item_generations(generation_id,vault_id,object_id,payload_path,size,sha256,committed_at,accepted_name)
                VALUES('g-\(vault)-\(id)','\(vault)','\(id)','/tmp/fixture',\(bytes),'fixture',\(time),'\(name)');
                """)
        }
    }
    func finish(_ id: String, at time: Int, vault: String = "v1") throws {
        try db.execute(sql: "UPDATE sync_operations_wal SET phase='succeeded',updated_at=\(time) WHERE operation_id='w-\(vault)-\(id)';")
    }
    func item(_ id: String, name: String, kind: SyncActivityKind = .upload, phase: SyncActivityPhase = .running, size: Int64? = nil, bytes: Int64? = nil, vault: String = "v1") -> SyncActivityItem {
        SyncActivityItem(id: "q-" + id, vaultId: vault, vaultName: vault, fileId: id, displayName: name,
                         relativePath: "/cipher/" + id, kind: kind, phase: phase, totalBytes: size, completedBytes: bytes)
    }
    try add("root", parent: nil, name: "Project", directory: true, bytes: 0, at: 10)
    try add("nested", parent: "root", name: "Nested", directory: true, bytes: 0, at: 11)
    // Typed directory acceptance preserves the exact legacy ID when an older timeline row lacks the mirror field.
    try db.execute(sql: "UPDATE sync_namespace_acceptances SET legacy_item_id=NULL WHERE operation_id='w-v1-nested';")
    try add("done", parent: "root", name: "done.bin", directory: false, bytes: 100, at: 12)
    try add("live", parent: "nested", name: "live.bin", directory: false, bytes: 900, at: 13)
    try add("failed", parent: "nested", name: "failed.bin", directory: false, bytes: 100, at: 14)
    try finish("root", at: 15)
    try finish("done", at: 16)
    try finish("nested", at: 17)
    try db.execute(sql: "UPDATE sync_operations_wal SET phase='failed' WHERE operation_id='w-v1-failed';")
    // A new, independent upload into an already confirmed directory must not be attached.
    try add("later", parent: "root", name: "later.bin", directory: false, bytes: 30, at: 30)
    try add("single", parent: nil, name: "Project", directory: false, bytes: 20, at: 31)
    // Identical names in another vault and another root are never merged.
    try add("other", parent: nil, name: "Project", directory: true, bytes: 0, at: 10, vault: "v2")
    try add("otherchild", parent: "other", name: "child", directory: false, bytes: 25, at: 11, vault: "v2")
    let current = [item("live", name: "live.bin", size: 900, bytes: 450),
                   item("failed", name: "failed.bin", phase: .failed, size: 100),
                   item("later", name: "later.bin"), item("single", name: "Project"),
                   item("otherchild", name: "child", size: 25, bytes: 0, vault: "v2")]
    let groups = try SyncTransferRootPresentation.read(database: db, vaultId: "v1", vaultName: "v1", activityItems: current)
    precondition(groups.count == 1, "Only the proven causal creation cohort groups")
    let group = groups[0]
    precondition(group.name == "Project" && group.members.count == 5 && group.completedCount == 3 && group.failedCount == 1)
    precondition(group.totalBytes == 1100 && group.completedBytes == 550 && group.progress == 0.5)
    precondition(group.members.first(where: { $0.name == "live.bin" })?.depth == 2)
    precondition(!group.members.contains(where: { $0.activity?.id == "q-later" || $0.activity?.id == "q-single" }))
    let others = try SyncTransferRootPresentation.read(database: db, vaultId: "v2", vaultName: "v2", activityItems: current)
    precondition(others.count == 1 && others[0].id != group.id && others[0].members.count == 2)
    let recovered = try SyncTransferRootPresentation.read(database: db, vaultId: "v1", vaultName: "v1", activityItems: current.filter { $0.id == "q-failed" })
    precondition(recovered.first?.id == group.id && recovered.first?.completedCount == 3, "Completed members survive a fresh snapshot and root confirmation")
    let nestedMirror = try SyncTransferRootPresentation.read(database: db, vaultId: "v1", vaultName: "v1",
        activityItems: [item("nested", name: "Nested", kind: .createDirectory, phase: .queued)])
    precondition(nestedMirror.first?.members.first(where: { $0.name == "Nested" })?.activity?.id == "q-nested",
                 "Typed directory legacy link prevents duplicated child and standalone rows")
    let mismatch = try SyncTransferRootPresentation.read(database: db, vaultId: "v1", vaultName: "v1", activityItems: [
        SyncActivityItem(id: "q-live", vaultId: "v1", vaultName: "v1", fileId: "wrong-object", displayName: "not same", relativePath: "-", kind: .upload, phase: .running)
    ])
    precondition(mismatch.isEmpty, "Mismatched accepted generation must remain a standalone row")
    let unknown = try SyncTransferRootPresentation.read(database: db, vaultId: "v1", vaultName: "v1", activityItems: [item("unknown", name: "not linked")])
    precondition(unknown.isEmpty, "Historic/unlinked rows are not guessed")
    print("TRANSFER ROOT PASS: nested causal root, exact vault identity, confirmed children, weighted bytes, failed count, independent later upload, mismatch and unlinked fallback")
}
