import Foundation
import CloudDriveContracts
import CloudDriveSupport
import Network

extension LocalWebDAVServer {
    func handleMoveOrCopy(localURL: URL, headers: [String: String], isMove: Bool, connection: NWConnection) {
        guard let destHeader = headers["destination"] else {
            sendResponse(connection: connection, status: "400 Bad Request", headers: ["Content-Length": "0"], body: nil)
            return
        }
        
        guard let destination = URLComponents(string: destHeader),
              destination.host == "127.0.0.1" || destination.host == "localhost" || destination.host == nil,
              destination.port == nil || destination.port == Int(port),
              let (destVaultId, destSub) = resolveVaultRouting(path: destHeader), destSub != "/" else {
            sendResponse(connection: connection, status: "400 Bad Request", headers: ["Content-Length": "0"], body: nil)
            return
        }
        lock.lock()
        let destBaseURL = registeredVaults[destVaultId]
        lock.unlock()
        guard let baseURL = destBaseURL, let targetDestURL = try? checkedLocalURL(base: baseURL, subPath: destSub),
              targetDestURL != localURL, !targetDestURL.path.hasPrefix(localURL.path + "/") else {
            sendResponse(connection: connection, status: "403 Forbidden", headers: ["Content-Length": "0"], body: nil)
            return
        }

        let fm = FileManager.default
        // If-Match 版本约束校验（针对源资源）
        var srcIsDir: ObjCBool = false
        let srcExists = fm.fileExists(atPath: localURL.path, isDirectory: &srcIsDir)
        guard srcExists else { sendResponse(connection: connection, status: "404 Not Found", headers: ["Content-Length": "0"], body: nil); return }
        if !ifMatchSatisfied(headers["if-match"], for: localURL, isDirectory: srcIsDir.boolValue) {
            logError(.system, "❌ LocalWebDAV \(isMove ? "MOVE" : "COPY") If-Match precondition failed: \(localURL.path)")
            sendPreconditionFailed(connection: connection)
            return
        }
        
        if fm.fileExists(atPath: targetDestURL.path) {
            // Do not unlink the old destination before a replacement is ready.
            // Our StorageClient always sends Overwrite:F for verified new destinations.
            sendPreconditionFailed(connection: connection)
            return
        }
        do {
            try fm.createDirectory(at: targetDestURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if isMove {
                try fm.moveItem(at: localURL, to: targetDestURL)
            } else {
                try fm.copyItem(at: localURL, to: targetDestURL)
            }
            var destIsDir: ObjCBool = false
            fm.fileExists(atPath: targetDestURL.path, isDirectory: &destIsDir)
            let etag = computeETag(for: targetDestURL, isDirectory: destIsDir.boolValue) ?? ""
            sendResponse(connection: connection, status: "201 Created", headers: [
                "Content-Length": "0",
                "ETag": etag
            ], body: nil)
        } catch {
            logError(.system, "❌ LocalWebDAV \(isMove ? "MOVE" : "COPY") failed: \(error)")
            sendResponse(connection: connection, status: "500 Internal Server Error", headers: ["Content-Length": "0"], body: nil)
        }
    }
}
