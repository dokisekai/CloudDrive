import Foundation

/// Directory pointer migration retains the same stable UUID/content directory.
public protocol DirectoryMoveVaultAccess: DirectoryTimelineVaultAccess {
    func validateDirectoryMoveMembers(_ projection:AcceptedDirectoryMoveProjection) throws
    func projectDirectoryMove(_ projection:AcceptedDirectoryMoveProjection) throws
    func validateDirectoryMoveProjection(_ projection:AcceptedDirectoryMoveProjection) throws
    func releaseDirectoryMoveProjection(_ projection:AcceptedDirectoryMoveProjection) throws
    func acquireDirectoryMoveAdmission(_ projection:AcceptedDirectoryMoveProjection) throws -> (any SyncNamespaceAdmission)?
    func acquireDirectoryMoveAdmission(_ projection:AcceptedDirectoryMoveProjection,deletePermit:DirectoryNamespaceMovePermit?) throws -> (any SyncNamespaceAdmission)?
    func acquireDirectoryMovePredecessorAdmission(operation:SyncOperation,sourceStableId:String,
        permit:DirectoryMovePredecessorPermit) throws -> (any SyncNamespaceAdmission)?
    func prepareDirectoryPointerMovePlan(operationId:String,oldName:String,oldParentId:String,directoryId:String,
        sourcePointerETag:String,sourceBackupETag:String,sourceNameETag:String?,newName:String,newParentId:String) async throws -> DirectoryPointerMovePlan
    func reserveDirectoryMoveMarker(_ plan:DirectoryPointerMovePlan) async throws -> DirectoryPointerMoveMarkerReceipt
    func reserveDirectoryMoveWrapper(_ receipt:DirectoryPointerMoveMarkerReceipt) async throws
    func publishDirectoryMoveName(_ receipt:DirectoryPointerMoveMarkerReceipt) async throws -> String?
    func publishDirectoryMoveTargetPointer(_ receipt:DirectoryPointerMoveMarkerReceipt,targetNameETag:String?) async throws -> String
    func verifyDirectoryMoveTarget(_ receipt:DirectoryPointerMoveMarkerReceipt,targetNameETag:String?,targetPointerETag:String) async throws -> DirectoryCreationPhysicalReceipt
    func deleteDirectoryMoveSourcePointer(_ receipt:DirectoryPointerMoveMarkerReceipt,targetNameETag:String?,targetPointerETag:String) async throws
    func verifyDirectoryMoveSourcePointerAbsent(_ receipt:DirectoryPointerMoveMarkerReceipt,targetNameETag:String?,targetPointerETag:String) async throws -> Bool
    func cleanupDirectoryMoveSourceName(_ receipt:DirectoryPointerMoveMarkerReceipt,targetNameETag:String?,targetPointerETag:String,allowDelete:Bool) async throws
    func cleanupDirectoryMoveSourceWrapper(_ receipt:DirectoryPointerMoveMarkerReceipt,targetNameETag:String?,targetPointerETag:String,allowDelete:Bool) async throws
    func finishDirectoryMoveMarker(_ receipt:DirectoryPointerMoveMarkerReceipt,targetNameETag:String?,targetPointerETag:String) async throws
}

public extension DirectoryMoveVaultAccess {
    func validateDirectoryMoveMembers(_ projection:AcceptedDirectoryMoveProjection) throws {
        for entry in projection.descendants {
            guard try resolveItemIdentifier(entry.stableId)==entry.objectId else {
                throw StorageError.indeterminateMutation("Directory MOVE child ownership changed")
            }
        }
    }

    func acquireDirectoryMoveAdmission(_ projection:AcceptedDirectoryMoveProjection,deletePermit:DirectoryNamespaceMovePermit?) throws -> (any SyncNamespaceAdmission)? {
        guard deletePermit==nil else {throw StorageError.notSupported("Directory MOVE deletion predecessor permit unavailable")}
        return try acquireDirectoryMoveAdmission(projection)
    }
}
