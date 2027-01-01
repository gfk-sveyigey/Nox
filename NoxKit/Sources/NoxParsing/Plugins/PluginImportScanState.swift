import Foundation

/// Automatic rescans share a foreground round. Alerts/file pickers can cause
/// inactive→active transitions; only background→active begins a new round.
@MainActor
public final class PluginImportScanState {
    private var deferredPaths = Set<String>()
    private var wasBackgrounded = false
    public init() {}

    public func updateScenePhase(isActive: Bool, isBackground: Bool) {
        if isBackground { wasBackgrounded = true }
        if isActive && wasBackgrounded {
            deferredPaths.removeAll()
            wasBackgrounded = false
        }
    }

    public func claimAutomatic(_ url: URL) -> Bool {
        deferredPaths.insert(url.standardizedFileURL.path).inserted
    }

    public func deferUntilNextRound(_ url: URL) {
        deferredPaths.insert(url.standardizedFileURL.path)
    }

    public func explicitlyRetry(_ urls: [URL]) -> [URL] {
        // Manual retry is explicit authorization to present again, without
        // changing the automatic deferral of any other file in the batch.
        for url in urls { deferUntilNextRound(url) }
        return urls
    }
}
