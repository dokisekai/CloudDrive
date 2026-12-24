import Foundation
import SQLite3
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence

func runAuditActivityClassificationRegression() throws {
    func check(_ condition: Bool, _ message: String) throws {
        guard condition else { throw NSError(domain:"AuditActivityClassification", code:1, userInfo:[NSLocalizedDescriptionKey:message]) }
        print("AUDIT PASS \(message)")
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("audit-focus-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AuditEventStore(databaseURL: root.appendingPathComponent("audit.db"))
    let oldSink = OperationAuditLog.eventSink
    OperationAuditLog.eventSink = { store.recordSync($0) }
    defer { OperationAuditLog.eventSink = oldSink }
    func record(_ file:String, _ op:OperationAuditLog.Op, _ result:OperationAuditLog.Result, _ cache:String?, _ detail:String, _ duration:Int? = nil) {
        OperationAuditLog.record(op:op,file:file,path:"-",crypto:"PLAIN",result:result,cache:cache,detail:detail,vaultId:"fixture",durationMs:duration)
    }
    record("copy-queued",.upload,.queued,"STAGED","source=appex")
    record("copy-uploaded",.upload,.ok,nil,"source=wal",2300)
    record("local-copy-read",.download,.ok,"HIT","source=appex mode=full",7000)
    record("remote-full",.download,.ok,"MISS","source=appex mode=full remoteReadMs=80",100)
    record("range",.download,.ok,"MISS","source=appex mode=partial",80)
    record("range-memory",.download,.ok,"HIT","source=appex mode=partial",8)
    record("preview",.download,.ok,"MISS","source=app mode=preview",30)
    record("export",.download,.ok,"MISS","source=app mode=export",200)
    record("unknown-old-read",.download,.ok,nil,"source=appex",8)
    record("remote-failure",.download,.fail,"MISS","source=appex mode=full phase=remoteRead reason=revision")
    record("directory-failure",.list,.fail,nil,"source=app phase=remoteRead reason=network")
    for i in 0..<12 { record("list-\(i)",.list,.ok,"MISS","source=app") }
    let all = store.fetchRecent(vaultId:"fixture",limit:100)
    let done = store.fetchRecent(vaultId:"fixture",limit:100,completedTransfersOnly:true)
    try check(Set(done.map(\.file)) == ["copy-uploaded","remote-full","export"],"completed transfers exclude local copies, ranges, preview, unproven historical reads and queued tasks")
    try check(done.first(where:{$0.file == "copy-uploaded"})?.durationMs == 2300,"confirmed upload keeps execution duration")
    let focus = store.fetchRecent(vaultId:"fixture",limit:100,scope:.important)
    try check(Set(focus.map(\.file)) == ["copy-queued","copy-uploaded","remote-full","range","export","remote-failure","directory-failure"],"important view keeps real transfers, queue and every failure")
    try check(store.fetchRecent(vaultId:"fixture",limit:1,scope:.important).first?.file == "directory-failure","scope applies before LIMIT")
    for scope in [AuditHistoryScope.important,.uploads,.downloads,.errors,.diagnostics] {
        try check(Set(store.fetchRecent(vaultId:"fixture",limit:100,scope:scope).map(\.file)) == Set(all.filter{$0.matches(scope)}.map(\.file)),"database and in-memory scope agree")
    }
    try check(all.count == 23,"original audit rows retained")
    try check(all.first(where:{$0.file == "remote-full"})?.detailField("remoteReadMs") == "80","read phase time distinct from request time")
    let first = store.fetchPage(vaultId: "fixture", pageSize: 5)
    let second = store.fetchPage(vaultId: "fixture", page: 1, pageSize: 5, anchor: first.anchor)
    try check(first.total == 23 && second.total == 23 && first.entries.count == 5 && second.entries.count == 5,
              "page total counts all retained matching rows")
    try check(Set(first.entries.map(\.id)).isDisjoint(with: second.entries.map(\.id)), "adjacent pages do not overlap")
    record("new-entry", .list, .ok, "MISS", "source=app")
    let anchored = store.fetchPage(vaultId: "fixture", page: 1, pageSize: 5, anchor: first.anchor)
    try check(anchored.entries.map(\.id) == second.entries.map(\.id) && anchored.total == 23, "new records do not shift an anchored page")
    let last = store.fetchPage(vaultId: "fixture", page: 99, pageSize: 5, anchor: first.anchor)
    try check(last.index == 4 && last.entries.count == 3, "clamp to last partial page")
    let uploads = store.fetchPage(vaultId: "fixture", pageSize: 1, scope: .uploads)
    try check(uploads.total == 2 && uploads.entries.count == 1, "filter applies before page and count")
    let found = store.fetchPage(vaultId: "fixture", query: "remote", pageSize: 1)
    try check(found.total >= 2 && found.entries.count == 1, "search considers entire retained history")
    let finder = store.fetchPage(vaultId: "fixture", pageSize: 2, source: .finder)
    try check(finder.total == store.fetchRecent(vaultId: "fixture").filter { $0.source == "访达" }.count, "source filter count matches entire history")
    let transfer = store.fetchPage(vaultId: "fixture", page: 1, pageSize: 2, completedTransfersOnly: true)
    try check(transfer.total == 3 && transfer.entries.count == 1, "completed transfer pagination excludes non-transfers")
    let none = store.fetchPage(vaultId: "fixture", query: "missing unique record", page: 3, pageSize: 2)
    try check(none.total == 0 && none.index == 0 && none.entries.isEmpty, "empty query resets page index")
    let lockedURL = root.appendingPathComponent("locked-audit.db")
    do {
        let initial = AuditEventStore(databaseURL: lockedURL)
        initial.recordSync(all[0])
    }
    var blocker: OpaquePointer?
    try check(sqlite3_open(lockedURL.path, &blocker) == SQLITE_OK, "open independent audit database connection")
    guard let blocker else { throw NSError(domain: "AuditPagination", code: 1) }
    defer { sqlite3_close(blocker) }
    try check(sqlite3_exec(blocker, "PRAGMA journal_mode=DELETE; BEGIN EXCLUSIVE;", nil, nil, nil) == SQLITE_OK, "hold exclusive concurrent database lock")
    let contended = AuditEventStore(databaseURL: lockedURL)
    try check(!contended.fetchPage().isAvailable && FileManager.default.fileExists(atPath: lockedURL.path),
              "temporarily busy audit DB is preserved and reported unavailable, not reset")
    try check(sqlite3_exec(blocker, "COMMIT;", nil, nil, nil) == SQLITE_OK, "release concurrent database lock")
    Thread.sleep(forTimeInterval: 2.1)
    let recovered = contended.fetchPage()
    try check(recovered.isAvailable && recovered.total == 1 && recovered.entries.first?.file == all[0].file,
              "audit DB retries in place and retains original row")
    let invalidURL = root.appendingPathComponent("invalid-audit.db")
    let originalBytes = Data("not a SQLite database; preserve for offline recovery".utf8)
    try originalBytes.write(to: invalidURL)
    let damaged = AuditEventStore(databaseURL: invalidURL)
    let preservedBytes = try Data(contentsOf: invalidURL)
    try check(!damaged.fetchPage().isAvailable && preservedBytes == originalBytes,
              "invalid database is preserved instead of silently rotated")
    let refusal = StorageAuditFailure(StorageError.serverError(statusCode:412,message:"sensitive fixture"))
    try check(refusal.reason == "revision" && refusal.status == 412,"structured error classification without raw body")
}
