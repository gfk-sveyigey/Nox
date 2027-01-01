import Foundation
import CryptoKit

/// Atomic primary/previous snapshots; malformed entries are quarantined separately, never erased by save.
public final class DownloadRecordStore {
    public let directory: URL
    public private(set) var error: String?
    private var writable = true
    public init(directory: URL) { self.directory = directory }
    private var primary: URL { directory.appendingPathComponent("downloads.json") }
    private var backup: URL { directory.appendingPathComponent("downloads.previous.json") }
    public struct Snapshot: Codable {
        public var schema = 1
        public var generation: UUID
        public var records: [DownloadRecord]
    }
    /// Persistence must never extend a session Cookie across process launches.
    /// This value copy leaves the active in-memory context untouched.
    public static func persistenceCopy(_ records: [DownloadRecord], generation: UUID, now: Date = .now) -> [DownloadRecord] {
        records.map { original in
            var record = original
            record.cookieHeader = nil
            var metadata = record.metadata ?? DownloadMetadata()
            var context: DownloadRequestContext
            if let scoped = metadata.requestContext, scoped.credentialGeneration == generation { context = scoped }
            else {
                context = .legacy(sourcePageURL: metadata.originalPageURL ?? record.refererURL,
                                  headers: metadata.requestHeaders ?? [:], generation: generation)
            }
            context.cookies.removeAll { $0.expires.map { $0 <= now } ?? true }
            metadata.requestContext = context
            metadata.requestHeaders = nil
            record.metadata = metadata
            return record
        }
    }

    public func load(legacyData: Data?, generation: UUID, now: Date = .now) -> (records: [DownloadRecord], generation: UUID) {
        let fm = FileManager.default
        let candidates: [Data] = [try? Data(contentsOf: primary), try? Data(contentsOf: backup), legacyData].compactMap { $0 }
        let epoch = (try? Data(contentsOf: directory.appendingPathComponent("credential-generation.json")))
            .flatMap { try? JSONDecoder().decode(UUID.self, from: $0) }
        // Neither a snapshot nor UserDefaults alone can re-authorize stored credentials.
        // A missing/corrupt fence or disagreement is an interrupted/uncertain revocation.
        let storedGeneration = candidates.isEmpty ? generation : (epoch == generation ? generation : UUID())
        for data in candidates {
            do {
                let object = try JSONSerialization.jsonObject(with: data)
                let root = object as? [String: Any]
                guard let entries = (object as? [Any]) ?? (root?["records"] as? [Any]) else {
                    try quarantine(data, label: "invalid-root"); continue
                }
                var seen = Set<UUID>()
                var records: [DownloadRecord] = []
                for entry in entries {
                    do {
                        let raw = try JSONSerialization.data(withJSONObject: entry, options: [.fragmentsAllowed, .sortedKeys])
                        var record = try JSONDecoder().decode(DownloadRecord.self, from: raw)
                        guard seen.insert(record.id).inserted else { throw DownloadRequestError.invalidResponse }
                        if record.status == .legacyCancelled {
                            record.status = (record.receivedBytes ?? 0) > 0 ? .paused : .notStarted
                            record.errorMessage = nil
                        } else if record.status == .downloading { record.status = .queued; record.errorMessage = nil }
                        record.progress = record.progress.isFinite ? min(max(record.progress, 0), 1) : 0
                        // Includes primary, previous and UserDefaults legacy snapshots.
                        records.append(contentsOf: Self.persistenceCopy([record], generation: storedGeneration, now: now))
                    } catch {
                        let raw = try JSONSerialization.data(withJSONObject: entry, options: [.fragmentsAllowed, .sortedKeys])
                        try quarantine(raw, label: "record")
                    }
                }
                return (records, storedGeneration)
            } catch {
                self.error = "Download snapshot recovery requires attention."
                do { try quarantine(data, label: "snapshot") } catch { writable = false }
            }
        }
        if !candidates.isEmpty { writable = false }
        if !fm.fileExists(atPath: directory.path) { try? fm.createDirectory(at: directory, withIntermediateDirectories: true) }
        return ([], storedGeneration)
    }
    @discardableResult
    public func save(_ records: [DownloadRecord], generation: UUID, now: Date = .now) -> Bool {
        guard writable else { error = "Original download evidence could not be preserved; saving is disabled."; return false }
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(Snapshot(generation: generation, records: Self.persistenceCopy(records, generation: generation, now: now)))
            if let previous = try? Data(contentsOf: primary), let sanitized = try sanitizedSnapshot(previous, generation: generation, now: now) {
                try sanitized.write(to: backup, options: .atomic)
            } else if let previous = try? Data(contentsOf: backup), let sanitized = try sanitizedSnapshot(previous, generation: generation, now: now) {
                // An invalid primary must not destroy the usable previous snapshot.
                try sanitized.write(to: backup, options: .atomic)
            }
            try data.write(to: primary, options: .atomic)
            let handle = try FileHandle(forWritingTo: primary); try handle.synchronize(); try handle.close()
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: primary.path)
            error = nil
            return true
        } catch { self.error = "Download records could not be saved; recovery journal retained."; return false }
    }
    /// Revocation also scrubs the previous snapshot. No raw credential values enter diagnostic evidence.
    @discardableResult
    public func scrubBackup() -> Bool {
        do {
            if let data = try? Data(contentsOf: backup) {
                // Preserve non-sensitive, recoverable record evidence before removing old credentials.
                try quarantine(data, label: "revoked-backup")
            }
            // Non-sensitive quarantine JSON remains recoverable; raw authentication evidence loses its key.
            for url in [backup, directory.appendingPathComponent("quarantine.key")] {
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            }
            return true
        } catch { self.error = "Old credential evidence could not be scrubbed."; return false }
    }
    private func sanitizedSnapshot(_ data: Data, generation: UUID, now: Date) throws -> Data? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["records"] as? [Any] else { return nil }
        var records: [DownloadRecord] = []
        for entry in entries {
            let raw = try JSONSerialization.data(withJSONObject: entry, options: [.fragmentsAllowed, .sortedKeys])
            do { records.append(try JSONDecoder().decode(DownloadRecord.self, from: raw)) }
            catch { try quarantine(raw, label: "previous-record") }
        }
        return try JSONEncoder().encode(Snapshot(generation: generation, records: Self.persistenceCopy(records, generation: generation, now: now)))
    }
    @discardableResult
    public func saveGeneration(_ generation: UUID) -> Bool {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("credential-generation.json")
            try JSONEncoder().encode(generation).write(to: url, options: .atomic)
            let handle = try FileHandle(forWritingTo: url); try handle.synchronize(); try handle.close()
            return true
        } catch { self.error = "Credential revocation could not be persisted."; return false }
    }
    private func quarantine(_ data: Data, label: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        func redacted(_ value: Any) -> Any {
            if let map = value as? [String: Any] {
                return map.reduce(into: [String: Any]()) { result, item in
                    let key = item.key.lowercased()
                    if ["cookieheader", "requestheaders", "requestcontext", "authorization", "cookie", "value"].contains(key) {
                        result[item.key] = "[redacted]"
                    } else if let text = item.value as? String,
                              ["id", "title", "quality", "format", "status", "parsername", "desiredfilename", "filename"].contains(key) {
                        result[item.key] = text
                    } else if let text = item.value as? String,
                              ["sourceurl", "refererurl", "originalpageurl", "fileurl"].contains(key) {
                        var url = URLComponents(string: text)
                        url?.query = nil; url?.fragment = nil; url?.user = nil; url?.password = nil
                        result[item.key] = url?.string ?? "[redacted]"
                    } else { result[item.key] = redacted(item.value) }
                }
            }
            if let array = value as? [Any] { return array.map(redacted) }
            if value is String { return "[redacted]" }
            return value
        }
        // Preserve exact raw evidence encrypted, including malformed JSON, with a local 0600 key.
        // Neither the key nor ciphertext is logged or copied into diagnostic JSON.
        let keyURL = directory.appendingPathComponent("quarantine.key")
        let key: SymmetricKey
        if let bytes = try? Data(contentsOf: keyURL) { key = SymmetricKey(data: bytes) }
        else {
            key = SymmetricKey(size: .bits256)
            try key.withUnsafeBytes { Data($0) }.write(to: keyURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
        }
        guard let encrypted = try AES.GCM.seal(data, using: key).combined else { throw DownloadRequestError.invalidResponse }
        let rawURL = directory.appendingPathComponent("quarantine-raw-" + UUID().uuidString + ".sealed")
        try encrypted.write(to: rawURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: rawURL.path)
        let object = (try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)).map(redacted)
            ?? ["unparseableByteCount": data.count]
        let evidence = try JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed, .sortedKeys])
        let url = directory.appendingPathComponent("quarantine-\(label)-\(UUID().uuidString).json")
        try evidence.write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
