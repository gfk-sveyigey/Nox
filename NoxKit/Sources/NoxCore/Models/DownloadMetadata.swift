import Foundation

/// Optional metadata: missing values mean the parser did not supply the information.
public struct DownloadMetadata: Codable, Hashable {
    public var originalPageURL: URL?
    public var parserName: String?
    public var requestContext: DownloadRequestContext?
    public var requestHeaders: [String: String]?
    /// Explicit HTML file downloads may legitimately return text/html.
    public var allowsHTMLResponse: Bool?
    /// Preserve the downloaded file instead of processing it as parsed media.
    public var isWebpageDownload: Bool?
    public var updateDates: [Date] = []
    public var completedAt: Date?

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case originalPageURL, parserName, requestContext, requestHeaders, allowsHTMLResponse, isWebpageDownload, updateDates, completedAt
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        originalPageURL = try? values.decode(URL.self, forKey: .originalPageURL)
        parserName = try? values.decode(String.self, forKey: .parserName)
        requestContext = try? values.decode(DownloadRequestContext.self, forKey: .requestContext)
        requestHeaders = try? values.decode([String: String].self, forKey: .requestHeaders)
        allowsHTMLResponse = try? values.decode(Bool.self, forKey: .allowsHTMLResponse)
        isWebpageDownload = try? values.decode(Bool.self, forKey: .isWebpageDownload)
        updateDates = (try? values.decode([Date].self, forKey: .updateDates)) ?? []
        completedAt = try? values.decode(Date.self, forKey: .completedAt)
    }
}
