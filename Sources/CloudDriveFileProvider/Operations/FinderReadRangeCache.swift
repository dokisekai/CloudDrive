import Foundation

/// Short-lived, bounded per-process byte snapshots of native revision-pinned
/// ranges. Only valid strong identities are admitted by the caller. Read admission
/// serializes same-file requests before this cache is consulted, so a repeated
/// range can reuse the first remote result without coupling callers' cancellation.
actor FinderReadRangeCache {
    static let shared = FinderReadRangeCache()
    struct Key: Hashable, Sendable {
        let vaultID: String
        let objectID: String
        let revision: String
        let lower: Int64
        let upper: Int64
    }
    private struct Entry: Sendable {
        let bytes: Data
        let expiresAt: Date
        var accessedAt: Date
    }
    private var entries: [Key: Entry] = [:]
    private var total = 0
    private let maxBytes: Int
    private let maxEntries: Int
    private let ttl: TimeInterval

    init(maxBytes: Int = 16 * 1024 * 1024, maxEntries: Int = 16, ttl: TimeInterval = 15) {
        self.maxBytes = maxBytes; self.maxEntries = maxEntries; self.ttl = ttl
    }

    private func purge(_ now: Date) {
        for key in entries.keys.filter({ entries[$0]!.expiresAt <= now }) {
            total -= entries.removeValue(forKey: key)!.bytes.count
        }
    }

    func get(_ key: Key, now: Date = Date()) -> Data? {
        purge(now)
        guard var entry = entries[key] else { return nil }
        entry.accessedAt = now
        entries[key] = entry
        return entry.bytes
    }

    func put(_ bytes: Data, key: Key, now: Date = Date()) {
        purge(now)
        guard !bytes.isEmpty, bytes.count <= maxBytes, maxEntries > 0 else { return }
        if let previous = entries.removeValue(forKey: key) { total -= previous.bytes.count }
        while entries.count >= maxEntries || total + bytes.count > maxBytes {
            guard let victim = entries.min(by: { $0.value.accessedAt < $1.value.accessedAt })?.key,
                  let removed = entries.removeValue(forKey: victim) else { return }
            total -= removed.bytes.count
        }
        entries[key] = Entry(bytes: bytes, expiresAt: now.addingTimeInterval(ttl), accessedAt: now)
        total += bytes.count
    }
}
