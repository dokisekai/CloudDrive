import Foundation
import CloudDriveContracts

/// Protocol-independent encrypted-vault discovery. Each call uses the selected
/// connection instance, never a process-wide mutable WebDAV singleton.
public enum StorageDirectoryBrowser {
    public static func browse(client: any StorageClient, path: String) async throws -> (currentIsVault: Bool, folders: [RemoteFolderItem]) {
        let base = "/" + path.split(separator: "/").joined(separator: "/")
        let entries = try await client.listDirectoryMetadata(path: base)
        let names = Set(entries.map(\.displayName))
        let isVault = names.contains("masterkey.cryptomator") || names.contains("vault.cryptomator") || (names.contains("salt") && names.contains("d"))
        let dirs = entries.filter { $0.isDirectory && !["d","f"].contains($0.displayName) && !$0.displayName.hasPrefix(".") }
        var folders: [RemoteFolderItem] = []
        for offset in stride(from: 0, to: dirs.count, by: 4) {
            let batch = dirs[offset..<min(offset+4,dirs.count)]
            let results = try await withThrowingTaskGroup(of: RemoteFolderItem.self) { group in
                for entry in batch {
                    let name = entry.displayName
                    guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { throw StorageError.invalidOperation }
                    let folderPath = (base == "/" ? "" : base) + "/" + name
                    group.addTask {
                        let hasMaster = try await client.exists(path: folderPath + "/masterkey.cryptomator")
                        let hasConfig = try await client.exists(path: folderPath + "/vault.cryptomator")
                        return RemoteFolderItem(path: folderPath, name: name, isVault: hasMaster || hasConfig)
                    }
                }
                var values: [RemoteFolderItem] = []
                for try await value in group { values.append(value) }
                return values
            }
            folders.append(contentsOf: results)
        }
        return (isVault, folders.sorted { $0.name.localizedCompare($1.name) == .orderedAscending })
    }
}
