import Foundation
import NoxCore

extension DownloadManager {
    struct ProbeResult {
        var supportsRanges = false
        var totalBytes: Int64?
        var identity: DownloadResourceIdentity?
        var error: String?
    }
    static func probe(url: URL, context: DownloadRequestContext, runGuard: DownloadRunGuard,
                      allowsCellularAccess: Bool, allowsHTMLResponse: Bool = false,
                      configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral }) async -> ProbeResult {
        do {
            let (_, response) = try await DownloadHTTPClient(context: context, runGuard: runGuard,
                allowsCellularAccess: allowsCellularAccess, configuration: configuration).fetch(url, limit: 1, headersOnly: true, range: "bytes=0-0")
            guard let finalURL = response.url else { throw DownloadRequestError.invalidResponse }
            let type = (response.mimeType ?? "").lowercased()
            if !allowsHTMLResponse && (type.contains("html") || type.contains("json") || type.contains("xml")) {
                throw DownloadRequestError.invalidMedia
            }
            let tag = DownloadResourceIdentity.strongETag(response.value(forHTTPHeaderField: "ETag"))
            var total = response.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
            if response.statusCode == 206 {
                guard let value = response.value(forHTTPHeaderField: "Content-Range"),
                      let range = DownloadContentRange(value), range.start == 0, range.end == 0 else {
                    throw DownloadRequestError.invalidRange
                }
                total = range.total
            }
            if let total, total <= 0 || total > DownloadResourceIdentity.maximumSupportedBytes {
                throw DownloadRequestError.invalidResponse
            }
            // Without a strong validator never combine multiple responses, even within this run.
            let identity = DownloadResourceIdentity(finalURL: finalURL, strongETag: tag, totalBytes: total)
            return ProbeResult(supportsRanges: response.statusCode == 206 && identity.permitsResume,
                               totalBytes: total, identity: identity)
        } catch { return ProbeResult(error: error is CancellationError ? L("Download cancelled.") : error.localizedDescription) }
    }
}
