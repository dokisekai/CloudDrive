import Foundation
import CloudDriveContracts
@testable import CloudDriveSync

/// Deterministic generated schedules exercise the real persistent queue API.
/// This is not a simulated worker or proof of real remote mutation: the oracle
/// deliberately only models accepted IDs, lane ordering and tag handoff.
func runQueueTimelinePropertyRegression() throws {
    struct Step {
        let lane: Int
        let generation: Int
        let isDelete: Bool
        let initialTag: String?
        var label: String { "L\(lane)-G\(generation)-\(isDelete ? "delete" : "upload")" }
        var owner: String { "owner-\(lane)-\(generation)" }
        var path: String { "/lane-\(lane)/same.bin" }
    }
    struct Row {
        let item: SyncQueueItem
        let step: Step
        var expectedTag: String?
    }
    struct RNG {
        var state: UInt64
        mutating func pick(_ upper: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 32) % UInt64(upper))
        }
    }
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    // All inputs, including source payload files, are generated in a unique
    // directory. No real vault, installed File Provider or network access.
    for seed in [UInt64(1), 2, 3, 7, 11, 19, 29, 41, 73, 123, 20261223, 0xC10D] {
        var rng = RNG(state: seed)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("queue-timeline-property-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dbURL = root.appendingPathComponent("queue.db")
        let payload = root.appendingPathComponent("payload.bin")
        try Data("isolated bytes".utf8).write(to: payload)
        var trace: [String] = []
        var oracle: [Int: [Row]] = [:]
        var retired: [Row] = []
        let vault = "property-vault"
        do {
            var queue = OfflineSyncQueue(queueURL: dbURL)
            func require(_ condition: Bool, _ reason: String) throws {
                guard condition else {
                    throw Failure(description: "QTP seed=\(seed) \(reason) failing prefix=\(trace.joined(separator: " | "))")
                }
            }
            func snapshot() throws {
                let actual = try queue.allItemsPersistent()
                let expected = oracle.values.flatMap { $0 }
                try require(Set(actual.map(\.id)) == Set(expected.map { $0.item.id }), "accepted operation lost or duplicated")
                for row in expected {
                    guard let item = actual.first(where: { $0.id == row.item.id }) else {
                        throw Failure(description: "QTP seed=\(seed) missing exact ID")
                    }
                    try require(item.operation.fileId == row.step.path && item.sourceStableId == row.step.owner
                                && item.vaultId == vault && item.expectedETag == row.expectedTag
                                && item.isPermanentFailure != true,
                                "identity/path/tag changed outside exact successor: \(row.step.label) actualTag=\(String(describing: item.expectedETag)) expected=\(String(describing: row.expectedTag))")
                }
            }
            // Each lane has multiple saves, explicit delete, same-name create,
            // and another delete/recreate. Across lanes, accept in seeded order.
            var specs: [Int: [Step]] = [:]
            for lane in 0..<3 {
                specs[lane] = [
                    .init(lane: lane, generation: 0, isDelete: false, initialTag: "\"base-\(lane)\""),
                    .init(lane: lane, generation: 0, isDelete: false, initialTag: "\"base-\(lane)\""),
                    .init(lane: lane, generation: 0, isDelete: true, initialTag: "\"base-\(lane)\""),
                    .init(lane: lane, generation: 1, isDelete: false, initialTag: nil),
                    .init(lane: lane, generation: 1, isDelete: false, initialTag: nil),
                    .init(lane: lane, generation: 1, isDelete: true, initialTag: nil),
                    .init(lane: lane, generation: 2, isDelete: false, initialTag: nil)
                ]
            }
            while true {
                let candidates = specs.keys.sorted().filter { !(specs[$0]?.isEmpty ?? true) }
                guard !candidates.isEmpty else { break }
                let lane = candidates[rng.pick(candidates.count)]
                guard let step = specs[lane]?.removeFirst() else { break }
                let operation: SyncOperation = step.isDelete
                    ? .delete(fileId: step.path, remotePath: step.path)
                    : .upload(fileId: step.path, localPath: payload.path, remotePath: step.path)
                trace.append("accept \(step.label)")
                let row = try queue.enqueuePersistent(operation, expectedETag: step.initialTag, vaultId: vault, sourceStableId: step.owner)
                oracle[lane, default: []].append(Row(item: row, step: step, expectedTag: step.initialTag))
                try snapshot()
            }

            // The independent lane must stay runnable while another lane's
            // transfer is claimed. Later same-name intents must not overtake.
            while true {
                let candidates = oracle.keys.sorted().filter { !(oracle[$0]?.isEmpty ?? true) }
                guard !candidates.isEmpty else { break }
                let lane = candidates[rng.pick(candidates.count)]
                guard let current = oracle[lane]?.first else { break }
                if let successor = oracle[lane]?.dropFirst().first {
                    trace.append("try premature \(successor.step.label)")
                    try require(try queue.claimItem(id: successor.item.id) == nil, "later same-slot operation overtook predecessor")
                }
                let cancelUnclaimed = !current.step.isDelete && rng.pick(4) == 0
                var nextTag: String? = nil
                if cancelUnclaimed {
                    trace.append("cancel \(current.step.label)")
                    let removed = try queue.removeUnstartedItemsPersistent(ids: [current.item.id])
                    try require(removed == [current.item.id], "unclaimed exact cancellation failed")
                    nextTag = current.expectedTag
                } else {
                    trace.append("claim \(current.step.label)")
                    try require(try queue.claimItem(id: current.item.id) != nil, "runnable lane blocked by unrelated op")
                    try require(try queue.claimItem(id: current.item.id) == nil, "same operation was claimed twice")
                    try require(try queue.removeUnstartedItemsPersistent(ids: [current.item.id]).isEmpty,
                                "cancel unstarted removed a claimed op")
                    if let other = candidates.first(where: { $0 != lane }), let head = oracle[other]?.first {
                        let excluded = Set(oracle.values.flatMap { $0 }.map { $0.item.id }).subtracting([head.item.id])
                        try require(try queue.nextReadyItem(excluding: excluded)?.id == head.item.id,
                                    "independent lane is not runnable while another is claimed")
                    }
                    // Re-open the actual SQLite queue while claiming remains
                    // durable, modelling restart without server assumptions.
                    if rng.pick(3) == 0 {
                        trace.append("reopen/reset \(current.step.label)")
                        queue = OfflineSyncQueue(queueURL: dbURL)
                        try queue.resetAbandonedItems(olderThan: 0)
                        try require(try queue.claimItem(id: current.item.id) == nil, "interrupted upload/delete became runnable")
                        try require(try queue.allItemsPersistent().first(where: { $0.id == current.item.id })?.startedAt != nil,
                                    "interrupted claim lost proof boundary")
                    }
                    // This is an explicit synthetic confirmed receipt, not a PUT.
                    nextTag = current.step.isDelete ? nil : "\"accepted-\(seed)-\(trace.count)\""
                    trace.append("complete \(current.step.label)")
                    _ = try queue.completeItem(id: current.item.id, fileId: current.step.path, etag: nextTag)
                }
                oracle[lane]?.removeFirst()
                if !current.step.isDelete, let successor = oracle[lane]?.first, successor.step.owner == current.step.owner {
                    oracle[lane]?[0].expectedTag = nextTag
                }
                retired.append(current)
                try snapshot()
                if !retired.isEmpty {
                    let late = retired[rng.pick(retired.count)]
                    trace.append("late receipt \(late.step.label)")
                    _ = try queue.completeItem(id: late.item.id, fileId: late.step.path, etag: "\"late-must-not-leak\"")
                    try snapshot()
                }
            }
            try require(try queue.allItemsPersistent().isEmpty, "confirmed/cancelled operations remained in queue")

            // Identical stable ID strings across vaults are never the same
            // acceptance. Shared legacy queue is deliberately exercised here;
            // real per-vault stores give additional physical isolation.
            trace.append("cross-vault-same-id")
            let a = try queue.enqueuePersistent(.upload(fileId: "/same", localPath: payload.path, remotePath: "/same"), expectedETag: "\"v1\"", vaultId: "V1", sourceStableId: "same-id")
            let b = try queue.enqueuePersistent(.upload(fileId: "/same", localPath: payload.path, remotePath: "/same"), expectedETag: "\"v2\"", vaultId: "V2", sourceStableId: "same-id")
            _ = try queue.completeItem(id: a.id, fileId: "/same", etag: "\"v1-new\"")
            let remaining = try queue.allItemsPersistent()
            try require(remaining.count == 1 && remaining.first?.id == b.id && remaining.first?.expectedETag == "\"v2\"",
                        "cross-vault completion leaked revision")
            try FileManager.default.removeItem(at: root)
        } catch {
            // Preserve the isolated DB and shortest observed failing action
            // prefix (first failed invariant); seed makes the sequence replayable.
            print("QTP failure fixture: \(root.path) seed=\(seed) prefix=\(trace.joined(separator: " | "))")
            throw error
        }
    }
    print("QTP: 12 deterministic real-queue schedules, 252 accepted intents; identity handoff, independent lanes, cancellation, restart/late receipt and cross-vault revision isolation passed")
}
