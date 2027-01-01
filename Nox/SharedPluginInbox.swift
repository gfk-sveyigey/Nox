import Foundation
import NoxCore
import NoxActivity

/// 与分享扩展共享的 App Group 收件箱。
///
/// The shared UUID.nxp protocol remains readable. System Inbox files retain
/// their scan identity; external file opens get a durable private copy.
@MainActor
enum SharedPluginInbox {
    static let appGroupIdentifier = DownloadStorage.appGroupIdentifier
    static let directoryName = "NoxPendingPlugins"

    /// 签名未包含 App Group 时返回 nil。
    static var directoryURL: URL? {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupIdentifier
        ) else {
            return nil
        }
        return container.appendingPathComponent(directoryName, isDirectory: true)
    }

    /// App Group 是否真正可用（签名没带能力时为 false）。
    static var isAvailable: Bool { directoryURL != nil }

    private static var privateDirectory: URL {
        DownloadStorage.applicationSupportDirectory
            .appendingPathComponent("Nox/IncomingPlugins", isDirectory: true)
    }

    private static var stores: [PluginTransferStore] {
        ([directoryURL].compactMap { $0 } + [privateDirectory]).map { PluginTransferStore(directoryURL: $0) }
    }

    /// 收件箱里待导入的插件，按文件名排序保证顺序稳定。
    static func pendingPluginURLs() -> [URL] {
        stores.flatMap { $0.pendingURLs() }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func contains(_ url: URL) -> Bool {
        stores.contains { $0.owns(url) }
    }

    static func stageIncomingFile(at sourceURL: URL) throws -> URL {
        // The system already owns this durable copy. Keeping the URL used by
        // the Inbox scan lets cancellation defer it and successful installation
        // clean up that same item, without leaving a second discoverable alias.
        if let inboxURL = systemInboxURL(for: sourceURL) { return inboxURL }
        if contains(sourceURL) { return sourceURL }
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<Data, Error>?
        NSFileCoordinator().coordinate(readingItemAt: sourceURL, options: [], error: &coordinationError) { url in
            result = Result { try Data(contentsOf: url) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        let data = try result.get()
        let copy = try PluginTransferStore(directoryURL: privateDirectory).stage(
            data, source: sourceURL.standardizedFileURL.path
        )
        LogStore.shared.info("incoming file staged · source=\(sourceURL.lastPathComponent) copy=\(copy.lastPathComponent) bytes=\(data.count)")
        return copy
    }

    private static func systemInboxURL(for sourceURL: URL) -> URL? {
        guard sourceURL.isFileURL,
              let values = try? sourceURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
        let inbox = DownloadStorage.documentsDirectory
            .appendingPathComponent("Inbox", isDirectory: true).standardizedFileURL
        let resolved = sourceURL.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.deletingLastPathComponent() == inbox.resolvingSymlinksInPath().standardizedFileURL else {
            return nil
        }
        // Use the scanner's spelling even when iOS supplies /private/var or a
        // provider alias. A symlink to an external file never qualifies above.
        return inbox.appendingPathComponent(resolved.lastPathComponent).standardizedFileURL
    }

    static func acknowledgeImported(_ url: URL) throws {
        guard let store = stores.first(where: { $0.owns(url) || $0.isAcknowledged(url) }) else {
            throw PluginTransferStore.TransferError.unsafePath
        }
        try store.acknowledgeImported(url)
    }
}
