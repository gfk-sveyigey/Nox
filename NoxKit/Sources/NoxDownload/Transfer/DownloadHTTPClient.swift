import Foundation
import NoxCore

/// No automatic redirects, cookie jar, credential storage or unbounded probe response body.
/// Each hop rebuilds a GET from the scoped snapshot and checks the revocable run lease.
struct DownloadHTTPClient: Sendable {
    let context: DownloadRequestContext
    let runGuard: DownloadRunGuard
    let allowsCellularAccess: Bool
    var configuration: @Sendable () -> URLSessionConfiguration = { .ephemeral }

    func fetch(_ initialURL: URL, limit: Int, headersOnly: Bool = false,
               range: String? = nil) async throws -> (Data, HTTPURLResponse) {
        let configuration = self.configuration()
        configuration.httpCookieStorage = nil; configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false; configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: DownloadNoRedirectDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var url = initialURL
        for _ in 0..<10 {
            try Task.checkCancellation(); try runGuard.check()
            var request = try context.applying(to: url, generation: context.credentialGeneration)
            request.allowsCellularAccess = allowsCellularAccess
            if let range { request.setValue(range, forHTTPHeaderField: "Range") }
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw DownloadRequestError.invalidResponse }
            if [301, 302, 303, 307, 308].contains(http.statusCode) {
                guard let value = http.value(forHTTPHeaderField: "Location"),
                      let next = URL(string: value, relativeTo: url)?.absoluteURL,
                      DownloadRequestContext.origin(of: next) != nil,
                      !(url.scheme == "https" && next.scheme != "https") else { throw DownloadRequestError.invalidURL }
                url = next
                continue
            }
            try runGuard.check()
            guard [200, 206].contains(http.statusCode) else { throw DownloadRequestError.invalidResponse }
            if headersOnly { return (Data(), http) } // Defer cancels the body immediately, even an infinite 200.
            if http.expectedContentLength > Int64(limit) { throw DownloadRequestError.invalidResponse }
            var data = Data()
            for try await byte in bytes {
                if data.count % 65536 == 0 { try Task.checkCancellation(); try runGuard.check() }
                guard data.count < limit else { throw DownloadRequestError.invalidResponse }
                data.append(byte)
            }
            try Task.checkCancellation(); try runGuard.check()
            guard !data.isEmpty, http.expectedContentLength < 0 || Int64(data.count) == http.expectedContentLength else {
                throw DownloadRequestError.invalidResponse
            }
            return (data, http)
        }
        throw DownloadRequestError.invalidResponse
    }
}

private final class DownloadNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else { completionHandler(.cancelAuthenticationChallenge, nil) }
    }
}
