import Foundation
import CloudDriveContracts

extension FTPStorageClient {
    func quote(_ first: String, _ second: String? = nil) async throws {
        for command in [first, second].compactMap({ $0 }) {
            guard !command.unicodeScalars.contains(where: {$0.value < 32 || $0.value == 127}) else { throw StorageError.invalidOperation }
        }
        // URL contains no credentials; commands never come from unvalidated names.
        _ = try await transport.perform(url: ftpURL(absolute: "/", directory: true), operation: .quote, command1: first, command2: second)
    }


}
