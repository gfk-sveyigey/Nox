import Foundation

public struct DownloadCookie: Codable, Hashable, Sendable {
    public var name: String
    public var value: String
    public var domain: String
    public var path: String
    public var isSecure: Bool
    public var isHTTPOnly: Bool
    public var isHostOnly: Bool
    public var expires: Date?

    public init(name: String, value: String, domain: String, path: String = "/",
                isSecure: Bool, isHTTPOnly: Bool, isHostOnly: Bool, expires: Date? = nil) {
        self.name = name; self.value = value; self.domain = domain; self.path = path
        self.isSecure = isSecure; self.isHTTPOnly = isHTTPOnly
        self.isHostOnly = isHostOnly; self.expires = expires
    }

    public func matches(_ url: URL, now: Date = .now) -> Bool {
        guard let host = url.host?.lowercased(), !name.isEmpty,
              !name.contains(where: { $0 == ";" || $0 == "=" || $0.isNewline }),
              !value.contains(where: { $0 == ";" || $0.isNewline }),
              expires.map({ $0 > now }) ?? true,
              !isSecure || url.scheme?.lowercased() == "https" else { return false }
        let domain = domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !domain.isEmpty, host == domain || (!isHostOnly && host.hasSuffix("." + domain)) else { return false }
        let encodedPath = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
        let targetPath = encodedPath.isEmpty ? "/" : encodedPath
        guard path.hasPrefix("/") else { return false }
        return targetPath == path || targetPath.hasPrefix(path.hasSuffix("/") ? path : path + "/")
    }
}

public struct DownloadScopedHeader: Codable, Hashable, Sendable {
    public var name: String
    public var value: String
    public var allowedOrigins: [String]
    public init(name: String, value: String, allowedOrigins: [String] = []) {
        self.name = name; self.value = value; self.allowedOrigins = allowedOrigins
    }
}

/// Capture generation before awaiting WebKit. This is never a global cookie jar.
public struct DownloadRequestContext: Codable, Hashable, Sendable {
    public var sourcePageURL: URL?
    public var headers: [DownloadScopedHeader]
    public var cookies: [DownloadCookie]
    public var credentialGeneration: UUID
    public var cookieAllowedOrigins: [String]
    public static let unrestrictedHeaderNames: Set<String> = ["accept", "accept-language", "user-agent"]

    public init(sourcePageURL: URL?, headers: [DownloadScopedHeader] = [], cookies: [DownloadCookie] = [],
                credentialGeneration: UUID, cookieAllowedOrigins: [String] = []) {
        self.sourcePageURL = sourcePageURL; self.headers = headers; self.cookies = cookies
        self.credentialGeneration = credentialGeneration; self.cookieAllowedOrigins = cookieAllowedOrigins
    }

    public static func origin(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host?.lowercased(), url.user == nil, url.password == nil else { return nil }
        let authority = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(scheme)://\(authority):\(url.port ?? (scheme == "https" ? 443 : 80))"
    }

    public var requiresRedirectFiltering: Bool {
        !cookies.isEmpty || sourcePageURL != nil || headers.contains {
            !Self.unrestrictedHeaderNames.contains($0.name.lowercased()) || !$0.allowedOrigins.isEmpty
        }
    }

    public static func legacy(sourcePageURL: URL?, headers: [String: String], generation: UUID) -> Self {
        Self(sourcePageURL: sourcePageURL, headers: headers.compactMap {
            unrestrictedHeaderNames.contains($0.key.lowercased()) ? DownloadScopedHeader(name: $0.key, value: $0.value) : nil
        }, credentialGeneration: generation)
    }

    public func applying(to url: URL, generation: UUID, now: Date = .now) throws -> URLRequest {
        guard credentialGeneration == generation else { throw DownloadRequestError.credentialsRevoked }
        guard let origin = Self.origin(of: url) else { throw DownloadRequestError.invalidURL }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
        request.httpMethod = "GET"; request.httpShouldHandleCookies = false
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let reserved: Set<String> = ["cookie", "set-cookie", "host", "content-length", "range", "if-range", "accept-encoding", "connection", "proxy-authorization", "referer"]
        for header in headers {
            let name = header.name.lowercased()
            guard !reserved.contains(name), !header.name.isEmpty,
                  header.name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
                  !header.value.contains(where: { $0.isNewline }),
                  header.allowedOrigins.contains(where: { URL(string: $0).flatMap(Self.origin) == origin }) ||
                    (header.allowedOrigins.isEmpty && Self.unrestrictedHeaderNames.contains(name)) else { continue }
            request.setValue(header.value, forHTTPHeaderField: header.name)
        }
        if let page = sourcePageURL, Self.origin(of: page) == origin {
            var components = URLComponents(url: page, resolvingAgainstBaseURL: false)
            components?.fragment = nil; components?.user = nil; components?.password = nil
            request.setValue(components?.url?.absoluteString, forHTTPHeaderField: "Referer")
        }
        let allowed = cookieAllowedOrigins.contains { URL(string: $0).flatMap(Self.origin) == origin }
        let cookie = cookies.filter { allowed && $0.matches(url, now: now) }.sorted { $0.path.count > $1.path.count }
            .map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        if !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        return request
    }

    private enum CodingKeys: String, CodingKey { case sourcePageURL, headers, cookies, credentialGeneration, cookieAllowedOrigins }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        sourcePageURL = try? values.decode(URL.self, forKey: .sourcePageURL)
        headers = (try? values.decode([DownloadScopedHeader].self, forKey: .headers)) ?? []
        cookies = (try? values.decode([DownloadCookie].self, forKey: .cookies)) ?? []
        credentialGeneration = try values.decode(UUID.self, forKey: .credentialGeneration)
        cookieAllowedOrigins = (try? values.decode([String].self, forKey: .cookieAllowedOrigins)) ?? []
    }

    public func withdrawingCredentials(generation: UUID) -> Self {
        Self(sourcePageURL: sourcePageURL, headers: headers.filter {
            Self.unrestrictedHeaderNames.contains($0.name.lowercased())
        }, credentialGeneration: generation)
    }
}

public enum DownloadRequestError: Error, LocalizedError {
    case credentialsRevoked, invalidURL, invalidResponse, invalidRange, changedResource, invalidMedia, unsupportedManifest(String)
    public var errorDescription: String? {
        switch self {
        case .credentialsRevoked: return L("Download credentials were cleared. Parse the source again.")
        case .invalidURL: return L("Unsupported download URL.")
        case .invalidResponse: return L("Invalid or unsuccessful download response.")
        case .invalidRange: return L("The server returned an invalid byte range. Retry to probe the resource again.")
        case .changedResource: return L("The remote resource changed. Retry to download its current version.")
        case .invalidMedia: return L("The response is empty or is not a supported media file.")
        case .unsupportedManifest(let reason): return String(format: L("Unsupported HLS manifest: %@"), reason)
        }
    }
}
