import Foundation
import CloudDriveSupport

private enum WebDAVConcurrencyFailure: Error { case assertion(String) }

private actor TransferPeak {
    private var active=0
    private var maximum=0
    func begin() { active+=1;maximum=max(maximum,active) }
    func finish() { active-=1 }
    func snapshot() -> (Int,Int) { (active,maximum) }
}
private actor PermitCancellationProbe {
    private var held: CheckedContinuation<Void, Never>?
    private(set) var holderEntered = false
    private(set) var cancelledFinished = false
    private(set) var cancelledDispatched = false
    private(set) var otherDispatched = false
    private(set) var nextDispatched = false

    func hold() async {
        await withCheckedContinuation { continuation in
            held = continuation
            holderEntered = true
        }
    }
    func release() { held?.resume(); held = nil }
    func markFinished() { cancelledFinished = true }
    func markCancelledDispatched() { cancelledDispatched = true }
    func markOtherDispatched() { otherDispatched = true }
    func markNextDispatched() { nextDispatched = true }
}
private final class LimitValue: @unchecked Sendable {
    private let lock=NSLock()
    private var current:Int
    init(_ value:Int){current=value}
    func get()->Int{lock.withLock{current}}
    func set(_ value:Int){lock.withLock{current=value}}
}

func runWebDAVConcurrencyRegressionTests() async throws {
    func require(_ condition:Bool,_ message:String) throws {
        if !condition {throw WebDAVConcurrencyFailure.assertion(message)}
    }
    try require(AsyncConcurrencyLimiter.webdavDefault === AsyncConcurrencyLimiter.storageDownloads
                && AsyncConcurrencyLimiter.webdavUploads === AsyncConcurrencyLimiter.storageUploads,
                "Legacy WebDAV aliases must use the same standard-protocol transfer lanes")
    try require(AsyncConcurrencyLimiter.storageDownloads !== AsyncConcurrencyLimiter.storageUploads,
                "Upload and download ceilings must remain independent")
    try require(AppSettings.readUploadConcurrency() == AppSettings.readWebDAVUploadConcurrency()
                && AppSettings.readDownloadConcurrency() == AppSettings.readWebDAVDownloadConcurrency(),
                "Existing app-group preferences are the shared setting values")
    let config=LimitValue(4)
    let limiter=AsyncConcurrencyLimiter(maxConcurrent:4,configuredLimit:{config.get()})
    func exercise(expected:Int) async throws {
        let peak=TransferPeak()
        try await withThrowingTaskGroup(of:Void.self){group in
            for _ in 0..<12 {
                group.addTask {
                    try await limiter.withPermit {
                        await peak.begin()
                        do { try await Task.sleep(nanoseconds:40_000_000) }
                        catch {await peak.finish();throw error}
                        await peak.finish()
                    }
                }
            }
            try await group.waitForAll()
        }
        let result=await peak.snapshot()
        try require(result.0==0 && result.1==expected,"Concurrent transfer peak must respect and reach configured limit")
    }
    try await exercise(expected:4)
    config.set(2)
    try await exercise(expected:2)
    config.set(6)
    try await exercise(expected:6)
    config.set(1)
    try await exercise(expected:1)
    try require(AppSettings.boundedWebDAVUploadConcurrency(-1)==1 && AppSettings.boundedWebDAVUploadConcurrency(100)==8,"WebDAV transfer preferences must remain bounded")
    // Deliberately occupy all download capacity. A queued cancellation must
    // finish before the active request ends, and must never invoke its closure.
    // An upload must proceed independently while the download lane is saturated.
    let download = AsyncConcurrencyLimiter(maxConcurrent: 1)
    let upload = AsyncConcurrencyLimiter(maxConcurrent: 1)
    let probe = PermitCancellationProbe()
    let holder = Task { try await download.withPermit { await probe.hold() } }
    while !(await probe.holderEntered) { await Task.yield() }
    let cancelled = Task {
        do { try await download.withPermit { await probe.markCancelledDispatched() } }
        catch is CancellationError { await probe.markFinished() }
    }
    // Give the queued task a scheduling window; even if cancellation races
    // registration, both paths are required to produce a prompt cancellation.
    try await Task.sleep(nanoseconds: 20_000_000)
    let next = Task { try await download.withPermit { await probe.markNextDispatched() } }
    let independent = Task { try await upload.withPermit { await probe.markOtherDispatched() } }
    cancelled.cancel()
    for _ in 0..<200 {
        let finished = await probe.cancelledFinished
        let other = await probe.otherDispatched
        if finished && other { break }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
    let finishedBeforeRelease = await probe.cancelledFinished
    let otherBeforeRelease = await probe.otherDispatched
    let nextBeforeRelease = await probe.nextDispatched
    await probe.release()
    try await holder.value
    try await cancelled.value
    try await independent.value
    try await next.value
    let cancelledDispatched = await probe.cancelledDispatched
    let nextDispatched = await probe.nextDispatched
    try require(finishedBeforeRelease, "Cancelled waiter must finish before occupied permit is released")
    try require(otherBeforeRelease, "Saturated download lane must not block upload lane")
    try require(!nextBeforeRelease && nextDispatched, "FIFO survivor must wait then acquire released permit")
    try require(!cancelledDispatched, "Cancelled waiter must never dispatch its transfer")
    // Also exercise immediately cancelled registration and permit accounting.
    let immediately = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        do { try await download.withPermit { await probe.markCancelledDispatched() } }
        catch is CancellationError { return true }
        return false
    }
    let immediateResult = try await immediately.value
    try require(immediateResult, "Cancellation before acquiring a permit must throw")
    let reusable = try await download.withPermit { true }
    try require(reusable, "Cancelled acquires must not leak capacity")
    print("✅ WebDAV bounded dynamic transfer concurrency 4→2→6→1, isolated lanes, waiter cancellation and permit accounting passed")
}
