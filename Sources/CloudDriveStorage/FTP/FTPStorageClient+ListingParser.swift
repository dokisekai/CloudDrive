import Foundation
import CloudDriveContracts

extension FTPStorageClient {
    /// MLSD per RFC 3659. Never silently convert malformed LIST or errors to
    /// an empty directory; symlinks/unknown types are rejected.
    func parseMLSD(_ text: String, basePath: String) throws -> [StorageResource] {
        let clean = basePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let prefix = clean.isEmpty ? "" : "/" + clean
        var results: [StorageResource] = [], seen = Set<String>()
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if line.isEmpty { continue }
            guard let split = line.firstIndex(of: " ") else { throw StorageError.invalidOperation }
            var facts: [String: String] = [:]
            for pair in line[..<split].split(separator: ";") {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard kv.count == 2 else { throw StorageError.invalidOperation }
                facts[String(kv[0]).lowercased()] = String(kv[1])
            }
            let name = String(line[line.index(after: split)...])
            let type = facts["type"]?.lowercased()
            if type == "cdir" || type == "pdir" || name == "." || name == ".." { continue }
            guard !name.isEmpty, !name.contains("/"), !name.contains("\\"), !name.unicodeScalars.contains(where: {$0.value < 32 || $0.value == 127}),
                  seen.insert(name).inserted, type == "file" || type == "dir" else { throw StorageError.invalidOperation }
            let isDir = type == "dir"
            guard isDir || (facts["size"].flatMap(Int64.init).map { $0 >= 0 } == true) else { throw StorageError.invalidOperation }
            results.append(StorageResource(path: prefix + "/" + name, displayName: name, isDirectory: isDir,
                                             contentLength: isDir ? 0 : Int64(facts["size"]!)!))
        }
        return results
    }
}
