import Foundation
import NoxCore

/// Native plugin networking follows redirects manually, before contacting the next host.
/// Each hop has an ephemeral session with neither a cookie jar nor credential storage.
@MainActor
final class PluginNetworkLoader {
    typealias Hop = @MainActor (URLRequest, Int) async throws -> (Data, HTTPURLResponse)
    private let hop: Hop
    init(hop: Hop? = nil) {
        self.hop = hop ?? { request, limit in try await BoundedHTTPHop(limit: limit).load(request) }
    }

    struct Result {
        let data: Data
        let response: HTTPURLResponse
        let blockedRedirect: URL?
    }

    private func stripCrossOriginHeaders(from request: inout URLRequest) {
        let allowedHeaders = ["accept", "accept-language", "user-agent", "content-type"]
        let fields = request.allHTTPHeaderFields ?? [:]
        // Remove fields explicitly instead of replacing the header dictionary.
        for field in fields.keys where !allowedHeaders.contains(field.lowercased()) {
            request.setValue(nil, forHTTPHeaderField: field)
        }
    }

    func load(_ initial: URLRequest, manifest: PluginManifest, page: WebPageContext,
              useCookies: Bool, maxBytes: Int, returnRedirectURL: Bool,
              validate: @MainActor () async throws -> Void, willRequest: @MainActor () throws -> Void = {}, received: @MainActor (Int) throws -> Void) async throws -> Result {
        guard manifest.permissions.contains("http") else { throw PluginError.executionFailed(L("插件没有 http 权限")) }
        guard useCookies == false || manifest.permissions.contains("cookies") else {
            throw PluginError.executionFailed(L("插件没有 cookies 权限"))
        }
        var request = initial
        let initialOrigin = initial.url.flatMap(BrowserOrigin.value)
        for _ in 0..<10 {
            try await validate()
            guard let url = request.url, manifest.allowsNetwork(url) else {
                throw PluginError.executionFailed(L("网络地址不在插件允许列表内"))
            }
            request.httpShouldHandleCookies = false
            request.setValue(nil, forHTTPHeaderField: "Cookie")
            request.setValue(nil, forHTTPHeaderField: "Cookie2")
            if url.flatOrigin != initialOrigin {
                stripCrossOriginHeaders(from: &request)
            }
            if useCookies {
                guard let sourceURL = page.pageURL, BrowserOrigin.isSame(sourceURL, url),
                      manifest.canHandle(sourceURL) else {
                    throw PluginError.executionFailed(L("Cookie 地址超出当前授权页面范围"))
                }
                let cookie = await page.cookieHeader(matching: url)
                try await validate()
                request.setValue(cookie, forHTTPHeaderField: "Cookie")
            }
            try await validate()
            try willRequest()
            let (data, response) = try await hop(request, maxBytes)
            try await validate()
            try received(data.count)
            guard [301, 302, 303, 307, 308].contains(response.statusCode),
                  let location = response.value(forHTTPHeaderField: "Location"),
                  let target = URL(string: location, relativeTo: url)?.absoluteURL else {
                return Result(data: data, response: response, blockedRedirect: nil)
            }
            // A disallowed Location can be returned as data, but is never requested.
            guard manifest.allowsNetwork(target) else {
                if returnRedirectURL { return Result(data: Data(), response: response, blockedRedirect: target) }
                throw PluginError.executionFailed(L("重定向地址不在插件允许列表内"))
            }
            let crossesOrigin = !BrowserOrigin.isSame(url, target)
            var next = request
            next.url = target
            if response.statusCode == 303 || ([301, 302].contains(response.statusCode) && request.httpMethod == "POST") {
                next.httpMethod = "GET"
                next.httpBody = nil
                next.setValue(nil, forHTTPHeaderField: "Content-Type")
            } else if crossesOrigin && !(request.httpBody?.isEmpty ?? true) {
                throw PluginError.executionFailed(L("不允许将请求正文重定向到其它来源"))
            }
            if crossesOrigin {
                stripCrossOriginHeaders(from: &next)
            }
            next.setValue(nil, forHTTPHeaderField: "Cookie")
            request = next
        }
        throw PluginError.executionFailed(L("重定向次数超过限制"))
    }
}

private extension URL {
    var flatOrigin: String? { BrowserOrigin.value(self) }
}

/// Limit bytes while receiving, rather than after URLSession buffers the entire body.
final class BoundedHTTPHop: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private let configuration: URLSessionConfiguration
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    private var response: HTTPURLResponse?
    private var bytes = Data()
    private var task: URLSessionDataTask?
    private var cancelled = false
    private lazy var session: URLSession = {
        let configuration = self.configuration
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }()

    init(limit: Int, configuration: URLSessionConfiguration = .ephemeral) {
        self.limit = max(0, limit)
        self.configuration = configuration
        super.init()
    }

    func load(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if cancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                let task = session.dataTask(with: request)
                self.task = task
                lock.unlock()
                task.resume()
            }
        }, onCancel: { self.cancel() })
    }

    private func cancel() {
        lock.lock()
        cancelled = true
        let task = task
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        task?.cancel()
        continuation?.resume(throwing: CancellationError())
        if task != nil { session.invalidateAndCancel() }
    }

    private func finish(_ result: Swift.Result<(Data, HTTPURLResponse), Error>) {
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
        session.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, response.expectedContentLength <= Int64(limit) else {
            completionHandler(.cancel)
            finish(.failure(PluginError.executionFailed(L("网络响应超过限制"))))
            return
        }
        self.response = http
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard data.count <= limit - bytes.count else {
            dataTask.cancel()
            finish(.failure(PluginError.executionFailed(L("网络响应超过限制"))))
            return
        }
        bytes.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)) }
        else if let response { finish(.success((bytes, response))) }
        else { finish(.failure(PluginError.executionFailed(L("不是有效的 HTTP 响应")))) }
    }
}
