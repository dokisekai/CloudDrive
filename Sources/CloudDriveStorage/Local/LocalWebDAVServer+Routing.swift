import Foundation
import CloudDriveContracts
import CloudDriveSupport
import Network

extension LocalWebDAVServer {
    // MARK: - 辅助处理
    
    func resolveVaultRouting(path: String) -> (vaultId: String, subPath: String)? {
        // HTTP request target or absolute Destination must be decoded exactly once.
        guard let c = URLComponents(string: path), c.query == nil, c.fragment == nil,
              !c.percentEncodedPath.lowercased().contains("%2f"), !c.percentEncodedPath.lowercased().contains("%5c"),
              let clean = c.percentEncodedPath.removingPercentEncoding,
              clean.hasPrefix("/"), !clean.contains("\\"),
              !clean.unicodeScalars.contains(where: {$0.value < 32 || $0.value == 127}),
              !clean.split(separator: "/").contains(where: {$0 == "." || $0 == ".."}) else { return nil }
        guard clean.hasPrefix("/v/") else { return nil }
        let components = clean.dropFirst(3).split(separator: "/", maxSplits: 2)
        guard components.count >= 2, String(components[1]) == accessToken else { return nil }
        let id=String(components[0])
        lock.lock(); let known=registeredVaults[id] != nil; lock.unlock()
        guard known else { return nil }
        return (id, components.count == 3 ? "/" + String(components[2]) : "/")
    }

    func checkedLocalURL(base: URL, subPath: String) throws -> URL {
        var target = base.standardizedFileURL.resolvingSymlinksInPath()
        for comp in subPath.split(separator: "/") {
            guard comp != ".", comp != ".." else { throw StorageError.permissionDenied }
            target = target.appendingPathComponent(String(comp))
            _ = try NASFileTransaction.statItem(target)
        }
        return target
    }
}
