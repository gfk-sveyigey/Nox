import Foundation

/// Optional metadata: missing values mean the parser did not supply the information.
public struct DownloadMetadata: Codable, Hashable {
    public var originalPageURL: URL?
    public var parserName: String?
    public var requestHeaders: [String: String]?
    /// Explicit HTML file downloads may legitimately return text/html.
    public var allowsHTMLResponse: Bool?
    /// Preserve the downloaded file instead of processing it as parsed media.
    public var isWebpageDownload: Bool?
    public var updateDates: [Date] = []
    public var completedAt: Date?

    public init() {}
}
