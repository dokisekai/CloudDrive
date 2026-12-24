import Foundation
import Network
import AppKit
import CloudDriveStorage
import CloudDriveContracts

/// External system browser + loopback-only callback. The listener accepts
/// only the exact PKCE attempt's state and closes when the attempt ends.
final class CloudOAuthLoopback: @unchecked Sendable {
    private enum Event: Sendable { case ready, callback(URL) }
    private let authorization: CloudOAuthAuthorization
    private let queue = DispatchQueue(label: "net.aabg.CloudDrive.oauth.loopback")
    private var listener: NWListener?
    private var finished = false
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var continuation: AsyncThrowingStream<Event, Error>.Continuation?

    init(authorization: CloudOAuthAuthorization) { self.authorization = authorization }

    @MainActor func authorize(desktopClientSecret: String?) async throws -> CloudOAuthTokens {
        let events = AsyncThrowingStream<Event, Error> { continuation in
            continuation.onTermination = { [weak self] _ in self?.queue.async { [weak self] in self?.finish(CancellationError()) } }
            queue.async { [self] in start(continuation) }
        }
        for try await event in events {
            try Task.checkCancellation()
            switch event {
            case .ready:
                guard NSWorkspace.shared.open(authorization.authorizationURL) else {
                    queue.async { [self] in finish(StorageError.authenticationFailed) }
                    throw StorageError.authenticationFailed
                }
            case .callback(let url):
                return try await authorization.exchange(callback: url, desktopClientSecret: desktopClientSecret)
            }
        }
        throw CancellationError()
    }

    private func start(_ continuation: AsyncThrowingStream<Event, Error>.Continuation) {
        self.continuation = continuation
        do {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: authorization.provider.callbackPort)!)
            let listener = try NWListener(using: params)
            self.listener = listener
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready: self.continuation?.yield(.ready)
                case .failed: self.finish(StorageError.networkError("OAuth loopback listener unavailable"))
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 180) { [weak self] in self?.finish(StorageError.networkError("OAuth authorization timed out")) }
        } catch { finish(StorageError.networkError("OAuth loopback port unavailable")) }
    }

    private func accept(_ connection: NWConnection) {
        guard !finished, connections.count < 8 else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 10) { [weak self, weak connection] in
            guard let self, let connection, self.connections.removeValue(forKey: id) != nil else { return }
            connection.cancel()
        }
        receive(connection, accumulated: Data())
    }

    private func receive(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, error in
            guard let self, !self.finished, self.connections[ObjectIdentifier(connection)] != nil else { return }
            var input = accumulated
            if let data { input.append(data) }
            guard input.count <= 8192, error == nil else { self.respond(connection, valid: false, callback: nil); return }
            if let boundary = input.range(of: Data("\r\n\r\n".utf8)),
               let text = String(data: input.prefix(upTo: boundary.lowerBound), encoding: .utf8),
               let line = text.components(separatedBy: "\r\n").first {
                let parts = line.split(separator: " ")
                if parts.count == 3, parts[0] == "GET", parts[1].hasPrefix("/oauth2/callback?"),
                   ["HTTP/1.1", "HTTP/1.0"].contains(String(parts[2])),
                   let url = URL(string: "http://127.0.0.1:\(self.authorization.provider.callbackPort)\(parts[1])"),
                   self.authorization.matchesCallback(url) {
                    self.respond(connection, valid: (try? self.authorization.authorizationCode(from: url)) != nil, callback: url)
                } else { self.respond(connection, valid: false, callback: nil) }
            } else if complete { self.respond(connection, valid: false, callback: nil) }
            else { self.receive(connection, accumulated: input) }
        }
    }

    private func respond(_ connection: NWConnection, valid: Bool, callback: URL?) {
        let body = valid ? "CloudDrive received the authorization. You can close this tab." : "Invalid OAuth callback; return to CloudDrive."
        let status = valid ? "200 OK" : "400 Bad Request"
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n\(body)"
        if let callback {
            // Take ownership before responding; another connection must never
            // replay the code. Stop new connections, let this response flush.
            guard !finished else { connection.cancel(); return }
            finished = true
            listener?.cancel(); listener = nil
            let id = ObjectIdentifier(connection)
            for (key, item) in connections where key != id { item.cancel() }
            connections = [id: connection]
            continuation?.yield(.callback(callback))
            continuation?.finish(); continuation = nil
        }
        connection.send(content: Data(response.utf8), completion: .contentProcessed { [weak self] _ in
            connection.cancel()
            self?.connections.removeValue(forKey: ObjectIdentifier(connection))
        })
    }

    private func finish(_ error: Error) {
        guard !finished else { return }
        finished = true; listener?.cancel(); listener = nil
        connections.values.forEach { $0.cancel() }; connections.removeAll()
        continuation?.finish(throwing: error); continuation = nil
    }
}
