import Foundation
import NoxActivity

/// Durable raw-byte outbox plus the compatible shared UUID.nxp inbox. Opening
/// a URL is never an acknowledgment; only the host receipt permits cleanup.
enum SharedPluginInbox {
    static let appGroupIdentifier = "group.com.aholic.nox"
    static let directoryName = "NoxPendingPlugins"

    static var directoryURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)?
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    private static var retryStore: PluginTransferStore {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return PluginTransferStore(directoryURL: root.appendingPathComponent("NoxShare/RetryOutbox", isDirectory: true))
    }

    static func stageForRetry(_ data: Data) throws -> URL {
        try retryStore.stage(data, source: "share attachment", recentReceiptInterval: 0)
    }

    static func pendingRetryURLs() -> [URL] { retryStore.pendingURLs() }

    static func store(_ data: Data, identity: UUID) throws -> URL {
        guard let directoryURL else { throw CocoaError(.fileWriteNoPermission) }
        return try PluginTransferStore(directoryURL: directoryURL).stage(data, identity: identity)
    }

    static func store(_ data: Data) -> URL? {
        guard let url = try? stageForRetry(data),
              let identity = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { return nil }
        return try? store(data, identity: identity)
    }

    static func hostAcknowledged(_ retryURL: URL) -> Bool {
        guard let directoryURL, let bytes = try? Data(contentsOf: retryURL) else { return false }
        let sharedURL = directoryURL.appendingPathComponent(retryURL.lastPathComponent)
        return PluginTransferStore(directoryURL: directoryURL).isAcknowledged(sharedURL, matching: bytes)
    }

    static func removeAcknowledgedRetry(_ retryURL: URL) throws {
        guard hostAcknowledged(retryURL) else { throw CocoaError(.fileWriteNoPermission) }
        try retryStore.acknowledgeImported(retryURL)
    }
}
