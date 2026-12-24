import Foundation
import Darwin
import CloudDriveSupport

func runUpgradeMaintenanceGateRegressionTests() throws {
    struct Failure: Error {}
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("upgrade-gate-fixture-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let marker = root.appendingPathComponent("maintenance.json")
    let token = UUID().uuidString
    let pid = getpid()
    func require(_ condition: Bool) throws { if !condition { throw Failure() } }
    try require(!UpgradeMaintenanceGate.isActive(at: marker))
    try UpgradeMaintenanceGate.acquire(at: marker, token: token, ownerPID: pid)
    try require(UpgradeMaintenanceGate.isActive(at: marker))
    try require(UpgradeMaintenanceGate.isOwned(at: marker, token: token, ownerPID: pid))
    try require(!UpgradeMaintenanceGate.isOwned(at: marker, token: UUID().uuidString, ownerPID: pid))
    do { try UpgradeMaintenanceGate.acquire(at: marker, token: UUID().uuidString, ownerPID: pid); throw Failure() }
    catch UpgradeMaintenanceGate.GateError.alreadyActive {}
    do { try UpgradeMaintenanceGate.release(at: marker, token: UUID().uuidString, ownerPID: pid); throw Failure() }
    catch UpgradeMaintenanceGate.GateError.ownershipMismatch {}
    do { try UpgradeMaintenanceGate.recoverAbandoned(at: marker); throw Failure() }
    catch UpgradeMaintenanceGate.GateError.ownerStillRunning {}
    try UpgradeMaintenanceGate.release(at: marker, token: token, ownerPID: pid)
    try require(!UpgradeMaintenanceGate.isActive(at: marker))
    let owner = Process()
    owner.executableURL = URL(fileURLWithPath: "/bin/sleep")
    owner.arguments = ["2"]
    try owner.run()
    defer { if owner.isRunning { owner.terminate() } }
    let childToken = UUID().uuidString
    let childPID = owner.processIdentifier
    try UpgradeMaintenanceGate.acquire(at: marker, token: childToken, ownerPID: childPID)
    try require(UpgradeMaintenanceGate.isOwned(at: marker, token: childToken, ownerPID: childPID))
    try UpgradeMaintenanceGate.release(at: marker, token: childToken, ownerPID: childPID)
    try UpgradeMaintenanceGate.acquire(at: marker, token: childToken, ownerPID: childPID)
    owner.waitUntilExit()
    try UpgradeMaintenanceGate.recoverAbandoned(at: marker)
    try require(!UpgradeMaintenanceGate.isActive(at: marker))
    do { try UpgradeMaintenanceGate.acquire(at: marker, token: childToken, ownerPID: childPID); throw Failure() }
    catch UpgradeMaintenanceGate.GateError.invalidOwner {}
    try Data("corrupt".utf8).write(to: marker)
    try require(UpgradeMaintenanceGate.isActive(at: marker))
    do { try UpgradeMaintenanceGate.recoverAbandoned(at: marker); throw Failure() }
    catch UpgradeMaintenanceGate.GateError.invalidMarker {}
    try require(UpgradeMaintenanceGate.isActive(at: marker))
    print("  ✅ UpgradeMaintenanceGate: exclusive token, live-owner refusal, dead-owner recovery, corrupt fail-closed")
}
