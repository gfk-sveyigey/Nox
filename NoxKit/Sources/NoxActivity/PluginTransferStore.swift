import CryptoKit
import Darwin
import Foundation

/// Raw-byte transport shared by the app and its extension. This never inspects
/// or installs a plugin. A receipt means the host explicitly acknowledged import.
public struct PluginTransferStore {
    public enum TransferError: Error {
        case unsafePath
        case alreadyImported
        case identityConflict
        case busy
    }

    private struct Metadata: Codable {
        let digest: String
        let byteCount: Int
        let source: String?
        let createdAt: Date
        var importedAt: Date?
    }

    public let directoryURL: URL
    private let fileManager: FileManager

    public init(directoryURL: URL, fileManager: FileManager = .default) {
        self.directoryURL = directoryURL.standardizedFileURL
        self.fileManager = fileManager
    }

    /// A pending byte-identical item reuses its existing URL. Retries with an
    /// explicit identity reuse UUID.nxp, including across extension launches.
    /// Recent receipts absorb duplicate system open-url callbacks.
    public func stage(
        _ data: Data,
        source: String? = nil,
        identity: UUID? = nil,
        now: Date = .now,
        recentReceiptInterval: TimeInterval = 5
    ) throws -> URL {
        try withExclusiveAccess {
            try stageLocked(data, source: source, identity: identity, now: now, recentReceiptInterval: recentReceiptInterval)
        }
    }

    private func stageLocked(
        _ data: Data, source: String?, identity: UUID?, now: Date, recentReceiptInterval: TimeInterval
    ) throws -> URL {
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let digest = Self.digest(data)
        if let identity {
            let destination = itemURL(identity)
            if isAcknowledged(destination) {
                guard read(receiptURL(for: destination))?.digest == digest else { throw TransferError.identityConflict }
                throw TransferError.alreadyImported
            }
            if fileManager.fileExists(atPath: destination.path) {
                guard owns(destination), try Data(contentsOf: destination) == data else {
                    throw TransferError.identityConflict
                }
                return destination
            }
        } else {
            for url in pendingURLs() where (try? Data(contentsOf: url)) == data { return url }
            if hasRecentReceipt(digest: digest, now: now, interval: recentReceiptInterval) { throw TransferError.alreadyImported }
        }

        let destination = itemURL(identity ?? UUID())
        guard destination.deletingLastPathComponent() == directoryURL else { throw TransferError.unsafePath }
        // Per-item atomic publication. A batch deliberately has individual results.
        try data.write(to: destination, options: .atomic)
        let metadata = Metadata(digest: digest, byteCount: data.count, source: source, createdAt: now)
        try write(metadata, at: metadataURL(for: destination))
        return destination
    }

    public func pendingURLs() -> [URL] {
        let urls = (try? fileManager.contentsOfDirectory(
            at: directoryURL, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return urls.filter { owns($0) && !isAcknowledged($0) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Direct regular UUID.nxp children only. Symlinks, outside paths and source
    /// documents never become eligible for transport cleanup.
    public func owns(_ url: URL) -> Bool {
        guard isItemPath(url),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true else { return false }
        return url.resolvingSymlinksInPath().deletingLastPathComponent()
            == directoryURL.resolvingSymlinksInPath()
    }

    public func isAcknowledged(_ url: URL) -> Bool {
        guard isItemPath(url), let metadata = read(receiptURL(for: url)), metadata.importedAt != nil else {
            return false
        }
        // A retained raw file must match its receipt; don't hide different bytes.
        if fileManager.fileExists(atPath: url.path) {
            guard owns(url), let data = try? Data(contentsOf: url) else { return false }
            return metadata.digest == Self.digest(data)
        }
        return true
    }

    public func isAcknowledged(_ url: URL, matching data: Data) -> Bool {
        isAcknowledged(url) && read(receiptURL(for: url))?.digest == Self.digest(data)
    }

    /// Call only after successful host installation. The durable receipt is
    /// written before removal so an extension can distinguish import from open().
    /// A failed write leaves the bytes pending; a repeated acknowledgment is safe.
    public func acknowledgeImported(_ url: URL, now: Date = .now) throws {
        try withExclusiveAccess { try acknowledgeLocked(url, now: now) }
    }

    private func acknowledgeLocked(_ url: URL, now: Date) throws {
        guard isItemPath(url) else { throw TransferError.unsafePath }
        if !fileManager.fileExists(atPath: url.path), isAcknowledged(url) { return }
        guard owns(url) else { throw TransferError.unsafePath }
        let data = try Data(contentsOf: url)
        let previous = read(metadataURL(for: url))
        let receipt = Metadata(
            digest: Self.digest(data), byteCount: data.count, source: previous?.source,
            createdAt: previous?.createdAt ?? now, importedAt: now
        )
        try write(receipt, at: receiptURL(for: url))
        try fileManager.removeItem(at: url)
        try? fileManager.removeItem(at: metadataURL(for: url))
    }

    private func itemURL(_ identity: UUID) -> URL {
        directoryURL.appendingPathComponent(identity.uuidString).appendingPathExtension("nxp")
    }

    /// Cooperating app/extension writers serialize the check-and-publish and
    /// receipt-and-delete operations. Never wait on the main thread for another
    /// process: a contended caller keeps its bytes and exposes an explicit retry.
    private func withExclusiveAccess<T>(_ operation: () throws -> T) throws -> T {
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let lockPath = directoryURL.appendingPathComponent(".transport.lock").path
        let descriptor = Darwin.open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(descriptor) }
        // Keep the POSIX call unqualified; Darwin.flock resolves to the C struct.
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK || errno == EAGAIN { throw TransferError.busy }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = flock(descriptor, LOCK_UN) }
        return try operation()
    }

    private func isItemPath(_ url: URL) -> Bool {
        url.isFileURL && url.standardizedFileURL.deletingLastPathComponent() == directoryURL
            && url.pathExtension.lowercased() == "nxp"
            && UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil
    }

    private func metadataURL(for url: URL) -> URL {
        directoryURL.appendingPathComponent(".metadata", isDirectory: true)
            .appendingPathComponent(url.deletingPathExtension().lastPathComponent).appendingPathExtension("json")
    }

    private func receiptURL(for url: URL) -> URL {
        directoryURL.appendingPathComponent(".receipts", isDirectory: true)
            .appendingPathComponent(url.deletingPathExtension().lastPathComponent).appendingPathExtension("json")
    }

    private func read(_ url: URL) -> Metadata? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Metadata.self, from: data)
    }

    private func write(_ metadata: Metadata, at url: URL) throws {
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(metadata).write(to: url, options: .atomic)
    }

    private func hasRecentReceipt(digest: String, now: Date, interval: TimeInterval) -> Bool {
        let directory = directoryURL.appendingPathComponent(".receipts", isDirectory: true)
        let urls = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls.contains { url in
            guard let receipt = read(url), let importedAt = receipt.importedAt else { return false }
            let age = now.timeIntervalSince(importedAt)
            return receipt.digest == digest && age >= 0 && age < interval
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
