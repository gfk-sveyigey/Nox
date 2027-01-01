import NoxDownload
import NoxState

// This standalone target does not compile or link the app's AppWiring.swift.
// Mirror its assembly conformance using AppState's real implementations.
@MainActor
extension AppState: DownloadStateStore {}
