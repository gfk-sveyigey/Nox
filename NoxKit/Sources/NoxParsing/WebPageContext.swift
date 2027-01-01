import Foundation
import WebKit
import NoxCore

@MainActor
public protocol WebPageContext: AnyObject {
    var pageURL: URL? { get }
    var userAgent: String? { get }
    var isValid: Bool { get }
    func validate() async throws
    func evaluate(_ script: String) async throws -> Any?
    func evaluateAsync(_ body: String, arguments: [String: Any]) async throws -> Any?
    func cookieHeader(matching url: URL?) async -> String?
    func documentTitle() async -> String?
}

public extension WebPageContext {
    var isValid: Bool { true }
    func validate() async throws {
        try Task.checkCancellation()
        guard isValid else { throw CancellationError() }
    }
}

/// A frozen document capability. No method silently follows the WebView to another page.
@MainActor
public final class WKWebPageContext: WebPageContext {
    private let webView: WKWebView
    public let pageURL: URL?
    public let userAgent: String?
    private let state: PageBridgeState?
    private let isCurrent: () -> Bool
    private let credentialToken: UUID?

    public init(webView: WKWebView, state: PageBridgeState? = nil, isCurrent: @escaping () -> Bool = { true }) {
        self.webView = webView
        self.pageURL = webView.url
        self.userAgent = webView.customUserAgent
        self.state = state
        self.isCurrent = isCurrent
        self.credentialToken = CredentialCaptureFence.shared.captureToken()
    }

    public var isValid: Bool {
        guard let credentialToken else { return false }
        return isCurrent() && webView.url == pageURL && CredentialCaptureFence.shared.isValid(credentialToken)
    }

    public func validate() async throws {
        try Task.checkCancellation()
        guard isValid else { throw CancellationError() }
        if let state {
            let live = try await webView.evaluateJavaScript("window.__noxPageState && window.__noxPageState()")
            try Task.checkCancellation()
            guard isValid, PageBridgeState(object: live) == state else { throw CancellationError() }
        }
    }

    private var identityGuard: String {
        guard state != nil else { return "" }
        return """
        const state = window.__noxPageState && window.__noxPageState();
        if (!state || state.document !== __noxDocument || state.route !== __noxRoute || state.url !== __noxURL) {
            throw new Error('Document expired');
        }
        """
    }

    public func evaluate(_ script: String) async throws -> Any? {
        try await evaluateAsync("return (0, eval)(__noxScript)", arguments: ["__noxScript": script])
    }

    public func evaluateAsync(_ body: String, arguments: [String: Any]) async throws -> Any? {
        try await validate()
        var inputs = arguments
        if let state {
            inputs["__noxDocument"] = state.document
            inputs["__noxRoute"] = state.route
            inputs["__noxURL"] = state.url.absoluteString
        }
        do {
            let result = try await webView.callAsyncJavaScript(identityGuard + "\n" + body, arguments: inputs, contentWorld: .page)
            try await validate()
            return result
        } catch is CancellationError { throw CancellationError() }
        catch {
            guard isValid else { throw CancellationError() }
            throw ParserError.scriptFailed(error.localizedDescription)
        }
    }

    public func documentTitle() async -> String? {
        (try? await evaluate("document.title")) as? String
    }

    /// Plugins additionally check their manifest; the page capability only grants its own origin.
    public func cookieHeader(matching url: URL?) async -> String? {
        guard let url, let source = pageURL, BrowserOrigin.isSame(source, url),
              let token = CredentialCaptureFence.shared.captureToken() else { return nil }
        do {
            try await validate()
            let cookies = await cookiesSnapshot()
            try await validate()
            guard CredentialCaptureFence.shared.isValid(token) else { return nil }
            let value = cookies.filter { Self.matches($0, url: url) }
                .sorted { $0.path.count > $1.path.count }
                .map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            return value.isEmpty ? nil : value
        } catch { return nil }
    }

    /// Reads only matching authorized targets into the transferable snapshot.
    public func downloadCookies(for targets: [URL], allowedOrigins: [String], includesSubresources: Bool = false) async throws -> [DownloadCookie] {
        guard let token = CredentialCaptureFence.shared.captureToken() else { throw CancellationError() }
        try await validate()
        let cookies = await cookiesSnapshot()
        try await validate()
        guard CredentialCaptureFence.shared.isValid(token) else { throw CancellationError() }
        let targets = targets.filter { target in
            guard let origin = DownloadRequestContext.origin(of: target) else { return false }
            return allowedOrigins.contains(origin)
        }
        return cookies.filter { cookie in
            targets.contains { target in
                if !includesSubresources { return Self.matches(cookie, url: target) }
                // HLS child paths are not known yet. Keep only this authorized
                // origin's cookies, retaining path semantics for each later hop.
                var probe = URLComponents(url: target, resolvingAgainstBaseURL: false)
                probe?.path = cookie.path
                return probe?.url.map { Self.matches(cookie, url: $0) } ?? false
            }
        }.map {
            DownloadCookie(name: $0.name, value: $0.value, domain: $0.domain, path: $0.path,
                           isSecure: $0.isSecure, isHTTPOnly: $0.isHTTPOnly,
                           isHostOnly: !$0.domain.hasPrefix("."), expires: $0.expiresDate)
        }
    }

    private func cookiesSnapshot() async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies {
                continuation.resume(returning: $0)
            }
        }
    }

    private static func matches(_ cookie: HTTPCookie, url: URL) -> Bool {
        DownloadCookie(name: cookie.name, value: cookie.value, domain: cookie.domain, path: cookie.path,
                       isSecure: cookie.isSecure, isHTTPOnly: cookie.isHTTPOnly,
                       isHostOnly: !cookie.domain.hasPrefix("."), expires: cookie.expiresDate).matches(url)
    }
}
