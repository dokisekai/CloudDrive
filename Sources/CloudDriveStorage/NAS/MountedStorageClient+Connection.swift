import Foundation
import CloudDriveContracts
import CloudDriveSupport
import NetFS
import UniformTypeIdentifiers
import CryptoKit

extension MountedStorageClient {
    public func testConnection() async throws -> Bool {
        do {
            let url = try resolveMountURL(for: "/")
            guard let status = try NASFileTransaction.statItem(url), NASFileTransaction.isDirectory(status) else { return false }
            return true
        } catch {
            return false
        }
    }
}
