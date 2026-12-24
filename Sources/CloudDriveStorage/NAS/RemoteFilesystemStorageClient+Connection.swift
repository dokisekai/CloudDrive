import Foundation
import CloudDriveContracts

extension RemoteFilesystemStorageClient {
    public func testConnection() async throws -> Bool {
        _ = try await listNamesOnly(path: "/")
        return true
    }
}
