import Foundation
@testable import CloudDriveSync
import CloudDriveContracts

// DEF-079（标准·崩溃恢复族，镜像 DEF-036-2）：pendingCommitEntries 单条 JSON decode 失败
// 改 try?+skip+log，不再整体 throw 中断 recoverJournalCommits 后续条目重放。
// 本套件投毒 1 条坏 JSON + 2 条好 JSON → 断言好条照常重放。未注册进 main.swift（手动/未来注册）。
private enum JournalDecodeFaultToleranceFailure: Error { case assertion(String) }

func runJournalDecodeFaultToleranceRegressionTests() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("journal-decode-fault-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    func makeService(_ name: String) -> SyncService {
        let directory = root.appendingPathComponent(name)
        return SyncService(vaultId: "decode-fault", metadataStore: SyncMetadataStore(metadataURL: directory.appendingPathComponent("metadata.json"), vaultId: "decode-fault"), queue: OfflineSyncQueue(queueURL: directory.appendingPathComponent("queue.json")), automaticallyProcessesQueue: false, notifiesFileProvider: false)
    }
    func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw JournalDecodeFaultToleranceFailure.assertion(message) }
    }

    // T-1：投毒 1 条坏 JSON + 2 条好 JSON → pendingCommitEntries 跳过坏条、返回 2 条好条（不 throw）。
    let svc = makeService("t1-poisoned")
    let goodItem1 = SyncQueueItem(id: "good-1", operation: .upload(fileId: "/good1", localPath: "/tmp/good1", remotePath: "/good1"))
    let goodItem2 = SyncQueueItem(id: "good-2", operation: .upload(fileId: "/good2", localPath: "/tmp/good2", remotePath: "/good2"))
    try svc.queue.persistCommitEntry(SyncCommitEntry(id: "enqueue:good-1", kind: .enqueue, item: goodItem1, metadataBefore: nil, metadataPrepared: nil, receipt: nil))
    // 投毒：在两条好条之间插入损坏 JSON 行（模拟磁盘损坏/部分写入）。
    try svc.queue.conn.execute(sql: "INSERT INTO sync_commit_journal(id, entry_json) VALUES ('poisoned', '{not valid json');")
    try svc.queue.persistCommitEntry(SyncCommitEntry(id: "enqueue:good-2", kind: .enqueue, item: goodItem2, metadataBefore: nil, metadataPrepared: nil, receipt: nil))

    let entries = try svc.queue.pendingCommitEntries()
    try require(entries.count == 2, "T-1: poisoned entry must be skipped, expected 2 entries got \(entries.count)")
    try require(entries.contains { $0.id == "enqueue:good-1" } && entries.contains { $0.id == "enqueue:good-2" }, "T-1: both good entries must survive the replay queue")
    try require(!entries.contains { $0.id == "poisoned" }, "T-1: poisoned entry must not appear in results")

    // T-2：非 create 的损坏 journal 条目没有安全重放路径，恢复必须显式 fail-closed
    // （不静默丢意图）；操作员修复后再次恢复，好条照常重放并销账。
    let svc2 = makeService("t2-recovery")
    let goodItem3 = SyncQueueItem(id: "good-3", operation: .upload(fileId: "/good3", localPath: "/tmp/good3", remotePath: "/good3"))
    let goodItem4 = SyncQueueItem(id: "good-4", operation: .upload(fileId: "/good4", localPath: "/tmp/good4", remotePath: "/good4"))
    try svc2.queue.persistCommitEntry(SyncCommitEntry(id: "enqueue:good-3", kind: .enqueue, item: goodItem3, metadataBefore: nil, metadataPrepared: nil, receipt: nil))
    try svc2.queue.conn.execute(sql: "INSERT INTO sync_commit_journal(id, entry_json) VALUES ('poisoned-2', '}}}corrupt{{{');")
    try svc2.queue.persistCommitEntry(SyncCommitEntry(id: "enqueue:good-4", kind: .enqueue, item: goodItem4, metadataBefore: nil, metadataPrepared: nil, receipt: nil))

    var failedClosed = false
    do { try svc2.recoverJournalCommits() } catch { failedClosed = true }
    try require(failedClosed, "T-2: a malformed non-create journal entry must fail recovery closed")
    try require(try svc2.queue.pendingCommitEntries().count == 2,
               "T-2: good entries must stay durable while the corruption is unresolved")
    try require(try svc2.queue.commitJournalContents().malformedEntryIDs == ["poisoned-2"],
               "T-2: the malformed identity must stay visible instead of disappearing")

    // 操作员清除损坏行后，好条照常重放并销账（单条坏数据不永久吞掉意图）。
    try svc2.queue.conn.execute(sql: "DELETE FROM sync_commit_journal WHERE id='poisoned-2';")
    try svc2.recoverJournalCommits()
    let remaining = try svc2.queue.pendingCommitEntries()
    try require(remaining.isEmpty, "T-2: good entries must be replayed and retired after the repair, expected 0 remaining got \(remaining.count)")

    print("✅ DEF-079 journal decode fault tolerance regression passed")
}
