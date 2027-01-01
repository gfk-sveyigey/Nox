import Foundation

/// Only a strong validator plus the actual response URL permits mixing separate requests.
public struct DownloadResourceIdentity: Codable, Equatable, Sendable {
    public static let maximumSupportedBytes: Int64 = 1 << 40
    public var finalURL: URL
    public var strongETag: String?
    public var totalBytes: Int64?
    public init(finalURL: URL, strongETag: String?, totalBytes: Int64?) {
        self.finalURL = finalURL; self.strongETag = strongETag; self.totalBytes = totalBytes
    }
    public var permitsResume: Bool { strongETag != nil && (totalBytes ?? 0) > 0 }
    public static func strongETag(_ value: String?) -> String? {
        guard let value, value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2,
              value.unicodeScalars.dropFirst().dropLast().allSatisfy({
                  $0.value == 0x21 || (0x23...0x7e).contains($0.value) || (0x80...0xff).contains($0.value)
              }) else { return nil }
        return value
    }
}

public struct DownloadContentRange: Equatable, Sendable {
    public let start: Int64
    public let end: Int64
    public let total: Int64
    public init?(_ value: String) {
        guard value.hasPrefix("bytes ") else { return nil }
        let halves = value.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard halves.count == 2, let total = Int64(halves[1]), total > 0 else { return nil }
        let bounds = halves[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]),
              start >= 0, end >= start, end < total else { return nil }
        self.start = start; self.end = end; self.total = total
    }
}

public enum DownloadResponseValidation {
    public static func validate(_ response: HTTPURLResponse, bytes: Int64, identity: DownloadResourceIdentity,
                                range: ClosedRange<Int64>?, allowsHTML: Bool) throws {
        guard response.url == identity.finalURL, bytes > 0,
              (response.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity" else {
            throw DownloadRequestError.changedResource
        }
        let type = (response.mimeType ?? "").lowercased()
        if !allowsHTML && (type.contains("html") || type.contains("json") || type.contains("xml")) {
            throw DownloadRequestError.invalidMedia
        }
        if let range {
            guard response.statusCode == 206,
                  let value = response.value(forHTTPHeaderField: "Content-Range"), let received = DownloadContentRange(value),
                  received.start == range.lowerBound, received.end == range.upperBound,
                  received.total == identity.totalBytes, bytes == range.upperBound - range.lowerBound + 1,
                  let tag = identity.strongETag,
                  DownloadResourceIdentity.strongETag(response.value(forHTTPHeaderField: "ETag")) == tag else {
                throw DownloadRequestError.invalidRange
            }
        } else {
            guard response.statusCode == 200 else { throw DownloadRequestError.invalidResponse }
            if let expected = identity.totalBytes, expected != bytes { throw DownloadRequestError.changedResource }
            if let tag = identity.strongETag,
               DownloadResourceIdentity.strongETag(response.value(forHTTPHeaderField: "ETag")) != tag {
                throw DownloadRequestError.changedResource
            }
        }
        if let length = response.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init), length != bytes {
            throw DownloadRequestError.invalidResponse
        }
    }
}
