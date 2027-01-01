import Foundation
import CryptoKit

/// Write-ahead binding. Publishing uses an atomic hard link: an existing destination is NEVER removed.
/// The source and journal survive until the record store confirms its durable snapshot.
public struct DownloadCommitStore {
    public struct Entry: Codable, Equatable {
        public var recordID: UUID
        public var filename: String
        public var stagedPath: String
        public var bytes: Int64
        public var sha256: String
    }
    public enum PublicationCheckpoint { case journalDurable, outputPublished }
    public var checkpoint: ((PublicationCheckpoint) throws -> Void)?
    public let root: URL
    public let documents: URL
    public let stagingRoot: URL
    public init(root: URL, documents: URL, stagingRoot: URL? = nil) {
        self.root = root; self.documents = documents
        self.stagingRoot = stagingRoot ?? root.deletingLastPathComponent().appendingPathComponent("Staging", isDirectory: true)
    }
    public static var live: Self {
        Self(root: DownloadStorage.rootDirectory.appendingPathComponent("Commits", isDirectory: true),
             documents: DownloadStorage.documentsDirectory)
    }
    private func journal(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString + ".json") }
    private func withdrawn(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString + ".withdrawn") }
    private func tombstone(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString + ".deleted") }
    public func isDeleted(_ id: UUID) -> Bool { FileManager.default.fileExists(atPath: tombstone(id).path) }
    public func hasPending(_ id: UUID) -> Bool { FileManager.default.fileExists(atPath: journal(id).path) }
    public static func digest(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    public func publish(recordID: UUID, source: URL, proposedFilename: String) throws -> Entry {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: documents, withIntermediateDirectories: true)
        guard !fm.fileExists(atPath: tombstone(recordID).path) else { throw CancellationError() }
        if let recovered = try recover(recordID: recordID) { return recovered }
        if fm.fileExists(atPath: withdrawn(recordID).path) { try fm.removeItem(at: withdrawn(recordID)) }
        let ext = String((proposedFilename as NSString).pathExtension.prefix(16))
        var stem = (proposedFilename as NSString).deletingPathExtension
        while stem.utf8.count > 120 { stem.removeLast() }
        stem = stem.components(separatedBy: CharacterSet(charactersIn: "/\\:\n\r")).joined(separator: "_")
        // A fresh nonce prevents an unrelated/pre-existing file from ever being claimed by basename.
        let filename = "\(stem) [\(recordID.uuidString)-\(UUID().uuidString)]" + (ext.isEmpty ? "" : "." + ext)
        let bytes = DownloadStorage.fileSize(at: source)
        guard bytes > 0 else { throw DownloadRequestError.invalidMedia }
        let handle = try FileHandle(forWritingTo: source)
        try handle.synchronize(); try handle.close()
        let entry = Entry(recordID: recordID, filename: filename, stagedPath: source.path,
                          bytes: bytes, sha256: try Self.digest(source))
        try JSONEncoder().encode(entry).write(to: journal(recordID), options: .atomic)
        let journalHandle = try FileHandle(forWritingTo: journal(recordID))
        try journalHandle.synchronize(); try journalHandle.close()
        try checkpoint?(.journalDurable)
        // link(2) has no-overwrite semantics and publishes a complete, already synchronized inode.
        try fm.linkItem(at: source, to: documents.appendingPathComponent(filename))
        try checkpoint?(.outputPublished)
        return entry
    }
    public func recover(recordID: UUID) throws -> Entry? {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: tombstone(recordID).path), !fm.fileExists(atPath: withdrawn(recordID).path), fm.fileExists(atPath: journal(recordID).path) else { return nil }
        let entry = try JSONDecoder().decode(Entry.self, from: Data(contentsOf: journal(recordID)))
        guard entry.recordID == recordID, entry.filename == (entry.filename as NSString).lastPathComponent,
              entry.filename.contains(recordID.uuidString), entry.bytes > 0 else { throw DownloadRequestError.invalidResponse }
        let target = documents.appendingPathComponent(entry.filename)
        let source = URL(fileURLWithPath: entry.stagedPath)
        if !fm.fileExists(atPath: target.path) {
            // A container relocation changes absolute prefixes. Rebase only within this record's staging tree.
            let staged = stagingRoot.appendingPathComponent(recordID.uuidString, isDirectory: true).appendingPathComponent(source.lastPathComponent)
            let candidate = source.path.hasPrefix(stagingRoot.appendingPathComponent(recordID.uuidString, isDirectory: true).path + "/") ? source : staged
            guard DownloadStorage.fileSize(at: candidate) == entry.bytes,
                  try Self.digest(candidate) == entry.sha256 else { throw DownloadRequestError.invalidMedia }
            try fm.createDirectory(at: documents, withIntermediateDirectories: true)
            try fm.linkItem(at: candidate, to: target)
        }
        guard DownloadStorage.fileSize(at: target) == entry.bytes, try Self.digest(target) == entry.sha256 else {
            throw DownloadRequestError.invalidMedia
        }
        return entry
    }
    public func withdrawPending(_ id: UUID) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try Data().write(to: withdrawn(id), options: .atomic)
        if let data = try? Data(contentsOf: journal(id)), let entry = try? JSONDecoder().decode(Entry.self, from: data),
           entry.recordID == id, entry.filename == (entry.filename as NSString).lastPathComponent {
            let url = documents.appendingPathComponent(entry.filename)
            if fm.fileExists(atPath: url.path), try Self.digest(url) == entry.sha256 { try fm.removeItem(at: url) }
        }
        try acknowledge(id)
    }
    public func acknowledge(_ id: UUID) throws {
        if FileManager.default.fileExists(atPath: journal(id).path) { try FileManager.default.removeItem(at: journal(id)) }
    }
    public func delete(_ id: UUID) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        // A durable tombstone precedes artifact/record removal and suppresses crash-time republishing.
        try Data().write(to: tombstone(id), options: .atomic)
        if let data = try? Data(contentsOf: journal(id)), let entry = try? JSONDecoder().decode(Entry.self, from: data),
           entry.recordID == id, entry.filename == (entry.filename as NSString).lastPathComponent {
            let url = documents.appendingPathComponent(entry.filename)
            if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        }
        try acknowledge(id)
    }
}
