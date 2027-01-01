import Foundation

/// The import transaction has no installation side effect until the user approves it.
/// UI presentation and inbox acknowledgement stay in the app target.
@MainActor
public final class PluginImportReview {
    public struct Item {
        public let url: URL
        public let sourceName: String
        public let inspection: PluginStore.Inspection
        public init(url: URL, sourceName: String, inspection: PluginStore.Inspection) {
            self.url = url
            self.sourceName = sourceName
            self.inspection = inspection
        }
    }
    public struct Outcome {
        public let url: URL
        public let result: Result<PluginStore.InstallResult, Error>
    }
    public enum State: Equatable { case pending, cancelled, completed }
    public let id = UUID()
    public let items: [Item]
    public private(set) var state: State = .pending
    private let store: PluginStore

    public init(items: [Item], store: PluginStore? = nil) {
        self.items = items
        self.store = store ?? .shared
    }
    public func cancel() { if state == .pending { state = .cancelled } }
    public func installAfterConfirmation() -> [Outcome] {
        guard state == .pending else { return [] }
        state = .completed
        return items.map { item in
            Outcome(url: item.url, result: Result {
                try store.install(from: item.url, expectedDigest: item.inspection.contentDigest)
            })
        }
    }
}
