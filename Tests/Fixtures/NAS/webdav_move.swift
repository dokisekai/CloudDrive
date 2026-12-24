import Foundation
import CloudDriveContracts
import CloudDriveStorage

struct FixtureFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

@main
struct Fixture {
    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 2, let url = URL(string: args[1]), url.host == "127.0.0.1" else {
            throw FixtureFailure("Loopback fixture URL required")
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config)
        let client = WebDAVClient(baseURL: url, username: "fixture", password: "fixture", session: session)
        let storage: any StorageClient = WebDAVStorageClient(webDAVClient: client)

        // An HTTP success without ETag means the MOVE was acknowledged;
        // nil denotes a committed operation whose target revision needs proof.
        for (source, target) in [("success201-source", "success201-target"), ("success204-source", "success204-target")] {
            let revision = try await storage.moveWithRevision(from: source, to: target, expectedETag: "\"source-v1\"")
            guard revision == nil else { throw FixtureFailure("Acknowledged MOVE unexpectedly synthesized target revision") }
            print("MOVE FIXTURE PASS \(source) acknowledged without target revision")
        }

        // No successful response, despite the server physically committing.
        // This must throw, not be converted to the successful nil above.
        do {
            _ = try await storage.moveWithRevision(from: "lost-source", to: "lost-target", expectedETag: "\"source-v1\"")
            throw FixtureFailure("Lost acknowledgement was mistaken for acknowledged MOVE")
        } catch let error as FixtureFailure {
            throw error
        } catch {
            print("MOVE FIXTURE PASS lost response throws (\(String(reflecting: type(of: error))))")
        }

        // A normal destination revision is kept intact.
        let verified = try await storage.moveWithRevision(from: "tag-source", to: "tag-target", expectedETag: "\"source-v1\"")
        guard verified == "\"target-v2\"" else { throw FixtureFailure("Acknowledged revision was not preserved") }
        print("MOVE FIXTURE PASS explicit target revision preserved")

        // Stale baseline cannot move the source.
        do {
            _ = try await storage.moveWithRevision(from: "stale-source", to: "stale-target", expectedETag: "\"stale\"")
            throw FixtureFailure("Stale conditioned MOVE succeeded")
        } catch let error as StorageError {
            guard error.statusCode == 412 else { throw error }
            print("MOVE FIXTURE PASS stale source revision rejected")
        }
    }
}
