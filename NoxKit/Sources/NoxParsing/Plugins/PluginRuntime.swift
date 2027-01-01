import CryptoKit
import Foundation
import UIKit
import WebKit
import NoxCore


/// 单个 `.nxp` 的 JavaScript 运行时。
///
/// 插件代码运行在独立的隐藏 `WKWebView` 中；页面 DOM / Cookie / 网络请求
/// 全部通过消息桥交回原生执行。原生截止独立于插件 JS，并在结束时释放旧沙箱。
@MainActor
final class PluginRuntime: NSObject {
    struct Deadlines {
        var prepare: Duration = .seconds(10)
        var parse: Duration = .seconds(30)
    }

    enum Stage: Equatable { case prepare, parse }

    struct DeadlineExceeded: LocalizedError {
        let stage: Stage
        var errorDescription: String? {
            PluginError.executionFailed(URLError(.timedOut).localizedDescription).errorDescription
        }
    }

    private static let handlerName = "nox"
    private static let maxResponseBytes = 16 * 1024 * 1024
    private static let maxTotalBytes = 32 * 1024 * 1024
    private static let maxRequests = 50

    private let manifest: PluginManifest
    private let source: String
    private let deadlines: Deadlines

    private(set) var webView: WKWebView?
    private var messageHandler: PluginMessageHandler?
    private var loadContinuation: CheckedContinuation<Void, Error>?
    private var parseContinuation: CheckedContinuation<[VideoVariant], Error>?
    private var evaluations: [UUID: CheckedContinuation<Any?, Error>] = [:]
    private var pageOperations: [UUID: (task: Task<Void, Never>, cancel: () -> Void)] = [:]
    private var operationTask: Task<Void, Never>?
    private var deadlineTask: Task<Void, Never>?
    private var deadlineID: UUID?
    private var currentPage: WebPageContext?
    private var requestCount = 0
    private var totalDownloadedBytes = 0
    private var parseSession: UUID?
    private var bridgeTasks: [UUID: Task<Void, Never>] = [:]
    private let networkLoader = PluginNetworkLoader()

    private func isCurrent(_ session: UUID) -> Bool {
        parseSession == session && currentPage?.isValid == true
    }

    private func finish(_ session: UUID, with result: Result<[VideoVariant], Error>) {
        guard parseSession == session, let continuation = parseContinuation else { return }
        // Invalidate first: draining a waiter or receiving an old WebKit callback
        // must never complete or tear down the next invocation.
        parseSession = nil
        parseContinuation = nil
        currentPage = nil
        deadlineID = nil
        deadlineTask?.cancel()
        deadlineTask = nil
        operationTask?.cancel()
        operationTask = nil
        for task in bridgeTasks.values { task.cancel() }
        bridgeTasks.removeAll()
        let load = loadContinuation
        loadContinuation = nil
        let pending = Array(evaluations.values)
        evaluations.removeAll()
        let pageWaiters = Array(pageOperations.values)
        pageOperations.removeAll()
        tearDown()
        load?.resume(throwing: CancellationError())
        for waiter in pending { waiter.resume(throwing: CancellationError()) }
        for waiter in pageWaiters {
            waiter.task.cancel()
            waiter.cancel()
        }
        continuation.resume(with: result)
    }

    /// A page capability may itself be waiting on WebKit. Its independent work
    /// captures the page, not this runtime, and cannot hold up native teardown.
    private func pageOperation<Value>(_ session: UUID, _ operation: @escaping @MainActor () async throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, Error>) in
            guard isCurrent(session), !Task.isCancelled else {
                continuation.resume(throwing: CancellationError())
                return
            }
            let id = UUID()
            let task = Task { @MainActor [weak self] in
                let result: Result<Value, Error>
                do {
                    try Task.checkCancellation()
                    result = .success(try await operation())
                } catch { result = .failure(error) }
                guard let self, self.parseSession == session,
                      self.pageOperations.removeValue(forKey: id) != nil else { return }
                continuation.resume(with: result)
            }
            pageOperations[id] = (task, { continuation.resume(throwing: CancellationError()) })
        }
    }

    private func validate(_ page: WebPageContext, session: UUID) async throws {
        try await pageOperation(session) { try await page.validate() }
        guard isCurrent(session), !Task.isCancelled else { throw CancellationError() }
    }

    private func armDeadline(_ stage: Stage, session: UUID) {
        deadlineTask?.cancel()
        let id = UUID()
        deadlineID = id
        let delay = stage == .prepare ? deadlines.prepare : deadlines.parse
        // This unstructured timer never joins a WebKit operation. A synchronous
        // JS loop cannot prevent it from resuming the native caller.
        deadlineTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.parseSession == session, self.deadlineID == id else { return }
            let error = DeadlineExceeded(stage: stage)
            self.logJavaScriptFailure(stage: stage == .prepare ? "prepare-deadline" : "parse-deadline", error: error)
            self.finish(session, with: .failure(error))
        }
    }

    private func bridgeTask(_ operation: @escaping @MainActor (UUID) async -> Void) {
        guard let session = parseSession, isCurrent(session), bridgeTasks.count < 4 else { return }
        let id = UUID()
        bridgeTasks[id] = Task { @MainActor [weak self] in
            guard let self, self.isCurrent(session), !Task.isCancelled else { return }
            await operation(session)
            self.bridgeTasks.removeValue(forKey: id)
        }
    }

    init(manifest: PluginManifest, source: String, deadlines: Deadlines = Deadlines()) {
        self.manifest = manifest
        self.source = source
        self.deadlines = deadlines
        super.init()
    }

    func parse(page: WebPageContext) async throws -> [VideoVariant] {
        guard parseSession == nil else {
            throw PluginError.executionFailed("同一插件不支持并发解析")
        }

        let session = UUID()
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                parseSession = session
                parseContinuation = continuation
                currentPage = page
                requestCount = 0
                totalDownloadedBytes = 0
                armDeadline(.prepare, session: session)
                operationTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    do {
                        let variants = try await self.run(page: page, session: session)
                        self.finish(session, with: .success(variants))
                    } catch {
                        self.finish(session, with: .failure(error))
                    }
                }
            }
        }, onCancel: {
            Task { @MainActor [weak self] in
                self?.finish(session, with: .failure(CancellationError()))
            }
        })
    }

    private func run(page: WebPageContext, session: UUID) async throws -> [VideoVariant] {
        try await validate(page, session: session)
        guard isCurrent(session), !Task.isCancelled else { throw CancellationError() }
        try await loadAndInstall(session: session)
        try await validate(page, session: session)
        guard isCurrent(session), !Task.isCancelled else { throw CancellationError() }

        let contextJSON = try Self.contextJSON(for: page, session: session)
        _ = try await evaluate(
            "window.__noxContext = JSON.parse(json)",
            arguments: ["json": contextJSON],
            session: session
        )

        try await validate(page, session: session)
        guard isCurrent(session), !Task.isCancelled else { throw CancellationError() }
        armDeadline(.parse, session: session)
        let raw: Any?
        do {
            raw = try await evaluate(
                "return await window.__noxParse()",
                arguments: [:],
                session: session
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logJavaScriptFailure(stage: "parse", error: error)
            throw PluginError.executionFailed(Self.describe(error))
        }

        try await validate(page, session: session)
        guard isCurrent(session), !Task.isCancelled else { throw CancellationError() }
        do {
            return try Self.decode(raw)
        } catch {
            LogStore.shared.error("[plugin:\(manifest.id)] stage=decode error=\(Self.describe(error))")
            throw error
        }
    }

    private func logJavaScriptFailure(stage: String, error: Error) {
        LogStore.shared.error("[plugin:\(manifest.id)] stage=\(stage) error=\(Self.describe(error))")
    }

    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        var parts = ["\(ns.domain) [\(ns.code)]: \(ns.localizedDescription)"]
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error {
            let nested = describe(underlying)
            if !parts.contains(nested) { parts.append("underlying=\(nested)") }
        }
        if let reason = ns.userInfo[NSLocalizedFailureReasonErrorKey] as? String,
           !reason.isEmpty,
           !parts.contains(reason) {
            parts.append("reason=\(reason)")
        }

        // WKWebView 的 JavaScriptException 通常把真正的 JS 错误放在
        // WKJavaScriptExceptionMessage / 行列号字段中，而不是 localizedDescription。
        let javascriptKeys = [
            "WKJavaScriptExceptionMessage",
            "WKJavaScriptExceptionLineNumber",
            "WKJavaScriptExceptionColumnNumber",
            "WKJavaScriptExceptionSourceURL"
        ]
        for key in javascriptKeys {
            guard let value = ns.userInfo[key] else { continue }
            let text = String(describing: value)
            if !text.isEmpty && !parts.contains(where: { $0.contains(text) }) {
                parts.append("\(key)=\(text)")
            }
        }
        return parts.joined(separator: " | ")
    }

    // MARK: - 装载

    private func loadAndInstall(session: UUID) async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let handler = PluginMessageHandler(runtime: self)
        configuration.userContentController.add(handler, name: Self.handlerName)
        messageHandler = handler

        let webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 1, height: 1),
            configuration: configuration
        )
        webView.navigationDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        self.webView = webView

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            loadContinuation = continuation
            webView.loadHTMLString(Self.harnessHTML, baseURL: nil)
        }
        // Callback-backed waiters remain owned by the native session even while
        // WebContent is busy. finish() drains them without awaiting WebKit.
        _ = try await evaluate(source, session: session)
        let value = try await evaluate("!!window.__noxDefinition", session: session)
        guard (value as? NSNumber)?.boolValue == true else {
            throw PluginError.executionFailed("插件没有调用 Nox.register")
        }
    }

    private func finishLoad() {
        guard let continuation = loadContinuation else { return }
        loadContinuation = nil
        continuation.resume()
    }

    private func evaluate(_ script: String, arguments: [String: Any]? = nil, session: UUID) async throws -> Any? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Any?, Error>) in
            guard isCurrent(session), !Task.isCancelled, let webView else {
                continuation.resume(throwing: CancellationError())
                return
            }
            let id = UUID()
            evaluations[id] = continuation
            if let arguments {
                webView.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page) { [weak self, weak webView] result in
                    self?.completeEvaluation(id, session: session, webView: webView, result: result.map { $0 as Any? })
                }
            } else {
                webView.evaluateJavaScript(script) { [weak self, weak webView] value, error in
                    let result: Result<Any?, Error> = error.map { .failure($0) } ?? .success(value)
                    self?.completeEvaluation(id, session: session, webView: webView, result: result)
                }
            }
        }
    }

    private func completeEvaluation(_ id: UUID, session: UUID, webView: WKWebView?, result: Result<Any?, Error>) {
        guard parseSession == session, let webView, self.webView === webView,
              let continuation = evaluations.removeValue(forKey: id) else { return }
        continuation.resume(with: result)
    }

    private func failLoad(_ error: Error) {
        guard let continuation = loadContinuation else { return }
        loadContinuation = nil
        continuation.resume(
            throwing: PluginError.executionFailed(error.localizedDescription)
        )
    }

    private func tearDown() {
        messageHandler?.runtime = nil
        if let webView {
            webView.navigationDelegate = nil
            webView.configuration.userContentController.removeScriptMessageHandler(
                forName: Self.handlerName
            )
            webView.stopLoading()
        }
        // Never wait for a navigation/evaluation in the expired document. The
        // next run creates a new WebView and a new nonpersistent data store.
        webView = nil
        messageHandler = nil
    }

    // MARK: - JavaScript → Native

    fileprivate func handleMessage(_ message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, message.webView === webView,
              let active = parseSession, isCurrent(active),
              let message = message.body as? [String: Any],
              message["session"] as? String == active.uuidString,
              let method = message["method"] as? String else {
            return
        }

        let id = (message["id"] as? NSNumber)?.intValue
        let params = message["params"] as? [String: Any] ?? [:]
        guard bridgeTasks.count < 4 else { reject(id, "同时进行的插件调用超过限制"); return }

        switch method {
        case "log":
            handleLog(id: id, params: params)
        case "page.eval":
            handlePageEval(id: id, params: params)
        case "page.title":
            handlePageTitle(id: id)
        case "cookies":
            handleCookies(id: id, params: params)
        case "http.request":
            handleHTTPRequest(id: id, params: params)
        case "crypto.sha1":
            handleCryptoDigest(id: id, params: params, algorithm: .sha1)
        case "crypto.sha256":
            handleCryptoDigest(id: id, params: params, algorithm: .sha256)
        case "crypto.hmacSha1":
            handleCryptoHMAC(id: id, params: params, algorithm: .sha1)
        case "crypto.hmacSha256":
            handleCryptoHMAC(id: id, params: params, algorithm: .sha256)
        case "crypto.base64Encode":
            handleBase64Encode(id: id, params: params)
        case "crypto.base64Decode":
            handleBase64Decode(id: id, params: params)
        default:
            reject(id, "未知插件调用：\(method)")
        }
    }

    private func handleLog(id: Int?, params: [String: Any]) {
        guard manifest.permissions.contains("log") else {
            reject(id, "插件没有 log 权限")
            return
        }

        let level = (params["level"] as? String ?? "info").lowercased()
        let message = params["message"] as? String ?? ""
        let line = "[plugin:\(manifest.id)] \(message)"

        switch level {
        case "error": LogStore.shared.error(line)
        case "warning", "warn": LogStore.shared.warning(line)
        default: LogStore.shared.info(line)
        }
        resolve(id, value: NSNull())
    }

    private func handlePageEval(id: Int?, params: [String: Any]) {
        guard manifest.permissions.contains("page.eval") else {
            reject(id, "插件没有 page.eval 权限")
            return
        }
        guard let page = currentPage else {
            reject(id, "当前没有可用的页面")
            return
        }

        let script = params["script"] as? String ?? ""
        guard !script.isEmpty else {
            resolve(id, value: NSNull())
            return
        }

        bridgeTask { session in
            do {
                try await self.validate(page, session: session)
                let value = try await self.pageOperation(session) {
                    try await page.evaluateAsync("return await (\(script))", arguments: [:])
                }
                try await self.validate(page, session: session)
                guard self.isCurrent(session), !Task.isCancelled else { return }
                self.resolve(id, value: value, session: session)
            } catch {
                self.reject(id, error.localizedDescription, session: session)
            }
        }
    }

    private func handlePageTitle(id: Int?) {
        guard manifest.permissions.contains("page.title") else {
            reject(id, "插件没有 page.title 权限")
            return
        }
        guard let page = currentPage else {
            reject(id, "当前没有可用的页面")
            return
        }

        bridgeTask { session in
            do {
                try await self.validate(page, session: session)
                let title = try await self.pageOperation(session) { await page.documentTitle() }
                try await self.validate(page, session: session)
                self.resolve(id, value: title.map { $0 as Any } ?? NSNull(), session: session)
            } catch { self.reject(id, error.localizedDescription, session: session) }
        }
    }

    private func handleCookies(id: Int?, params: [String: Any]) {
        guard manifest.permissions.contains("cookies") else {
            reject(id, "插件没有 cookies 权限")
            return
        }
        guard let page = currentPage else {
            reject(id, "当前没有可用的页面")
            return
        }

        let url = (params["url"] as? String).flatMap(URL.init(string:)) ?? page.pageURL
        guard let url, let sourceURL = page.pageURL, manifest.canHandle(sourceURL),
              BrowserOrigin.isSame(sourceURL, url) else {
            reject(id, "Cookie 地址超出当前授权页面范围")
            return
        }
        bridgeTask { session in
            do {
                try await self.validate(page, session: session)
                let value = try await self.pageOperation(session) { await page.cookieHeader(matching: url) ?? "" }
                try await self.validate(page, session: session)
                self.resolve(id, value: value, session: session)
            } catch { self.reject(id, error.localizedDescription, session: session) }
        }
    }

    // MARK: - Crypto

    private enum CryptoDigestAlgorithm {
        case sha1
        case sha256
    }

    private func handleCryptoDigest(
        id: Int?,
        params: [String: Any],
        algorithm: CryptoDigestAlgorithm
    ) {
        guard manifest.permissions.contains("crypto") else {
            reject(id, "插件没有 crypto 权限")
            return
        }

        let text = params["text"] as? String ?? ""
        let data = Data(text.utf8)
        let digest: [UInt8]

        switch algorithm {
        case .sha1:
            digest = Array(Insecure.SHA1.hash(data: data))
        case .sha256:
            digest = Array(SHA256.hash(data: data))
        }

        resolve(id, value: digest.map { String(format: "%02x", $0) }.joined())
    }

    private func handleCryptoHMAC(
        id: Int?,
        params: [String: Any],
        algorithm: CryptoDigestAlgorithm
    ) {
        guard manifest.permissions.contains("crypto") else {
            reject(id, "插件没有 crypto 权限")
            return
        }

        let keyText = params["key"] as? String ?? ""
        let text = params["text"] as? String ?? ""
        let key = SymmetricKey(data: Data(keyText.utf8))
        let data = Data(text.utf8)
        let code: [UInt8]

        switch algorithm {
        case .sha1:
            code = Array(HMAC<Insecure.SHA1>.authenticationCode(for: data, using: key))
        case .sha256:
            code = Array(HMAC<SHA256>.authenticationCode(for: data, using: key))
        }

        resolve(id, value: code.map { String(format: "%02x", $0) }.joined())
    }

    private func handleBase64Encode(id: Int?, params: [String: Any]) {
        guard manifest.permissions.contains("crypto") else {
            reject(id, "插件没有 crypto 权限")
            return
        }

        let text = params["text"] as? String ?? ""
        resolve(id, value: Data(text.utf8).base64EncodedString())
    }

    private func handleBase64Decode(id: Int?, params: [String: Any]) {
        guard manifest.permissions.contains("crypto") else {
            reject(id, "插件没有 crypto 权限")
            return
        }

        let text = params["text"] as? String ?? ""
        guard
            let data = Data(base64Encoded: text),
            let value = String(data: data, encoding: .utf8)
        else {
            reject(id, "Base64 内容无法解码为 UTF-8 文本")
            return
        }

        resolve(id, value: value)
    }

    private func handleHTTPRequest(id: Int?, params: [String: Any]) {
        guard manifest.permissions.contains("http") else {
            reject(id, "插件没有 http 权限")
            return
        }
        guard requestCount < Self.maxRequests else {
            reject(id, "单次解析最多允许 \(Self.maxRequests) 个网络请求")
            return
        }
        guard let page = currentPage else {
            reject(id, "当前没有可用的页面")
            return
        }
        guard let urlString = params["url"] as? String,
              let url = URL(string: urlString),
              manifest.allowsNetwork(url) else {
            reject(id, "网络地址不在插件允许列表内")
            return
        }

        let method = (params["method"] as? String ?? "GET").uppercased()
        guard ["GET", "POST", "PUT", "PATCH", "DELETE"].contains(method) else {
            reject(id, "不支持的 HTTP 方法：\(method)")
            return
        }

        let useCookies = (params["useCookies"] as? NSNumber)?.boolValue ?? false
        guard !useCookies || manifest.permissions.contains("cookies") else {
            reject(id, "插件没有 cookies 权限")
            return
        }

        let timeout = min(max((params["timeoutMs"] as? NSNumber)?.intValue ?? 20_000, 1_000), 30_000)
        let responseType = params["responseType"] as? String ?? "text"

        bridgeTask { session in
            do {
                try await self.validate(page, session: session)
                var request = URLRequest(url: url)
                request.httpMethod = method
                request.timeoutInterval = TimeInterval(timeout) / 1_000
                if let headers = params["headers"] as? [String: Any] {
                    guard headers.count <= 64 else { throw PluginError.executionFailed("请求头数量超过限制") }
                    var headerBytes = 0
                    for (name, value) in headers {
                        let lower = name.lowercased()
                        guard !name.isEmpty, name.utf8.count < 256,
                              name.range(of: "^[A-Za-z0-9!#$%&'*+.^_|~-]+$", options: .regularExpression) != nil,
                              !["cookie", "cookie2", "host", "content-length", "connection"].contains(lower),
                              !lower.hasPrefix("proxy-"), !lower.hasPrefix("sec-") else { continue }
                        let text = String(describing: value)
                        guard text.utf8.count <= 8192, !text.contains("\r"), !text.contains("\n") else {
                            throw PluginError.executionFailed("请求头超过限制或格式无效")
                        }
                        headerBytes += name.utf8.count + text.utf8.count
                        guard headerBytes <= 32 * 1024 else { throw PluginError.executionFailed("请求头总大小超过限制") }
                        request.setValue(text, forHTTPHeaderField: name)
                    }
                }
                if let body = params["body"] as? String, !body.isEmpty {
                    guard body.utf8.count <= 1024 * 1024 else { throw PluginError.executionFailed("请求正文超过 1 MiB 限制") }
                    request.httpBody = Data(body.utf8)
                }
                let loader = self.networkLoader
                let manifest = self.manifest
                let maxBytes = min(Self.maxResponseBytes, Self.maxTotalBytes - self.totalDownloadedBytes)
                let outgoing = request
                let result = try await self.pageOperation(session) { [weak self] in
                    try await loader.load(outgoing, manifest: manifest, page: page,
                        useCookies: useCookies, maxBytes: maxBytes,
                        returnRedirectURL: (params["returnRedirectURL"] as? NSNumber)?.boolValue ?? false,
                        validate: {
                            try await page.validate()
                            guard let self, self.isCurrent(session), !Task.isCancelled else { throw CancellationError() }
                        }, willRequest: {
                            guard let self, self.isCurrent(session), !Task.isCancelled else { throw CancellationError() }
                            guard self.requestCount < Self.maxRequests else {
                                throw PluginError.executionFailed("网络请求次数超过限制")
                            }
                            self.requestCount += 1
                        }, received: { count in
                            guard let self, self.isCurrent(session), !Task.isCancelled else { throw CancellationError() }
                            guard self.totalDownloadedBytes <= Self.maxTotalBytes - count else {
                                throw PluginError.executionFailed("单次解析下载量超过 32 MiB 限制")
                            }
                            self.totalDownloadedBytes += count
                        })
                }
                try await self.validate(page, session: session)
                guard self.isCurrent(session), !Task.isCancelled else { return }
                var headers: [String: String] = [:]
                if result.blockedRedirect == nil {
                    for (name, value) in result.response.allHeaderFields {
                        // Cookies are exclusively mediated by the page capability.
                        if String(describing: name).lowercased() != "set-cookie" {
                            headers[String(describing: name)] = String(describing: value)
                        }
                    }
                }
                let body: String
                if responseType == "base64" { body = result.data.base64EncodedString() }
                else { body = String(data: result.data, encoding: .utf8) ?? String(data: result.data, encoding: .isoLatin1) ?? "" }
                self.resolve(id, value: ["status": result.response.statusCode,
                    "url": (result.blockedRedirect ?? result.response.url ?? url).absoluteString,
                    "headers": headers, "body": body], session: session)
            } catch { self.reject(id, error.localizedDescription, session: session) }
        }
    }

    private func resolve(_ id: Int?, value: Any?, session: UUID? = nil) {
        guard let active = session ?? parseSession, isCurrent(active),
              let id, let webView else { return }

        let validValue: Any = value ?? NSNull()
        let envelope: [String: Any] = ["value": validValue]
        guard JSONSerialization.isValidJSONObject(envelope),
              let data = try? JSONSerialization.data(withJSONObject: envelope),
              let json = String(data: data, encoding: .utf8) else {
            reject(id, "插件返回值无法序列化")
            return
        }

        webView.callAsyncJavaScript(
            "window.__noxBridge.resolve(id, JSON.parse(json).value)",
            arguments: ["id": id, "json": json],
            in: nil, in: .page, completionHandler: nil
        )
    }

    private func reject(_ id: Int?, _ message: String, session: UUID? = nil) {
        guard let active = session ?? parseSession, isCurrent(active), let id, let webView else { return }
        webView.callAsyncJavaScript(
            "window.__noxBridge.reject(id, message)",
            arguments: ["id": id, "message": message],
            in: nil, in: .page, completionHandler: nil
        )
    }

    // MARK: - 结果转换

    private static func contextJSON(for page: WebPageContext, session: UUID) throws -> String {
        let url = page.pageURL
        let components = url.flatMap {
            URLComponents(url: $0, resolvingAgainstBaseURL: false)
        }
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }

        let appVersion = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? ""

        let context: [String: Any] = [
            "session": session.uuidString,
            "url": url?.absoluteString ?? "",
            "host": url?.host ?? "",
            "path": url?.path ?? "",
            "query": query,
            "userAgent": page.userAgent.map { $0 as Any } ?? NSNull(),
            "appVersion": appVersion,
            "locale": AppLocale.current.identifier
        ]

        let data = try JSONSerialization.data(withJSONObject: context)
        guard let string = String(data: data, encoding: .utf8) else {
            throw PluginError.executionFailed("无法生成插件上下文")
        }
        return string
    }

    private static func decode(_ raw: Any?) throws -> [VideoVariant] {
        guard let object = raw as? [String: Any],
              let rawVariants = object["variants"] as? [Any] else {
            throw PluginError.executionFailed("插件没有返回 variants")
        }

        guard rawVariants.count <= 100 else {
            throw PluginError.executionFailed("插件返回的清晰度超过 100 项")
        }

        let variants: [VideoVariant] = rawVariants.compactMap { item in
            guard let item = item as? [String: Any],
                  let urlString = item["url"] as? String,
                  let url = URL(string: urlString),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                return nil
            }

            return VideoVariant(
                quality: item["quality"] as? String ?? "",
                format: item["format"] as? String ?? "",
                url: url,
                suggestedTitle: (object["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }

        guard !variants.isEmpty else {
            throw ParserError.noVideoVariants
        }
        return variants
    }
}

// MARK: - WKNavigationDelegate

extension PluginRuntime: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // The sandbox may load its initial local harness only. Plugin navigation
        // cannot become an alternate network channel around the native loader.
        let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
        let local = ["about", "applewebdata"].contains(scheme)
        decisionHandler(self.webView === webView && local && loadContinuation != nil ? .allow : .cancel)
    }

    func webView(
        _ webView: WKWebView,
        didFinish navigation: WKNavigation!
    ) {
        guard self.webView === webView else { return }
        finishLoad()
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: Error
    ) {
        guard self.webView === webView else { return }
        failLoad(error)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        guard self.webView === webView else { return }
        failLoad(error)
    }
}

// MARK: - 弱引用消息代理

/// `WKUserContentController` 会强持有 handler；用代理避免和 WebView 形成环。
@MainActor
private final class PluginMessageHandler: NSObject, WKScriptMessageHandler {
    weak var runtime: PluginRuntime?

    init(runtime: PluginRuntime) {
        self.runtime = runtime
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        runtime?.handleMessage(message)
    }
}

// MARK: - 沙箱页面

private extension PluginRuntime {
    static let harnessHTML = #"""
<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline' 'unsafe-eval'; style-src 'unsafe-inline'; connect-src 'none'; img-src 'none';">
</head>
<body>
<script>
(function () {
  "use strict";

  var pending = new Map();
  var nextID = 1;

  window.__noxContext = {
    url: "",
    host: "",
    path: "",
    query: {},
    userAgent: null,
    appVersion: "",
    locale: ""
  };

  function send(method, params) {
    return new Promise(function (resolve, reject) {
      var id = nextID++;
      pending.set(id, { resolve: resolve, reject: reject });
      try {
        window.webkit.messageHandlers.nox.postMessage({
          id: id,
          session: window.__noxContext.session,
          method: method,
          params: params || {}
        });
      } catch (error) {
        pending.delete(id);
        reject(error);
      }
    });
  }

  window.__noxBridge = {
    resolve: function (id, value) {
      var entry = pending.get(id);
      if (entry) {
        pending.delete(id);
        entry.resolve(value);
      }
    },
    reject: function (id, message) {
      var entry = pending.get(id);
      if (entry) {
        pending.delete(id);
        entry.reject(new Error(message));
      }
    }
  };

  window.Nox = {
    apiVersion: 1,
    register: function (definition) {
      if (window.__noxDefinition) {
        throw new Error("Nox.register 只能调用一次");
      }
      window.__noxDefinition = definition;
    },
    log: function (message) {
      send("log", { level: "info", message: String(message) });
    }
  };

  var ctx = {
    get url() { return window.__noxContext.url; },
    get host() { return window.__noxContext.host; },
    get path() { return window.__noxContext.path; },
    get query() { return window.__noxContext.query; },
    get userAgent() { return window.__noxContext.userAgent; },
    get appVersion() { return window.__noxContext.appVersion; },
    get locale() { return window.__noxContext.locale; },
    log: function (level, message) {
      return send("log", { level: String(level), message: String(message) });
    },
    sleep: function (milliseconds) {
      var value = Math.min(Math.max(Number(milliseconds) || 0, 0), 5000);
      return new Promise(function (resolve) { setTimeout(resolve, value); });
    },
    page: {
      eval: function (script) {
        return send("page.eval", { script: String(script) });
      },
      title: function () {
        return send("page.title", {});
      }
    },
    cookies: function (url) {
      return send("cookies", { url: url || null });
    },
    crypto: {
      sha1: function (text) {
        return send("crypto.sha1", { text: String(text) });
      },
      sha256: function (text) {
        return send("crypto.sha256", { text: String(text) });
      },
      hmacSha1: function (key, text) {
        return send("crypto.hmacSha1", { key: String(key), text: String(text) });
      },
      hmacSha256: function (key, text) {
        return send("crypto.hmacSha256", { key: String(key), text: String(text) });
      },
      base64Encode: function (text) {
        return send("crypto.base64Encode", { text: String(text) });
      },
      base64Decode: function (text) {
        return send("crypto.base64Decode", { text: String(text) });
      }
    },
    http: {
      request: function (options) {
        return send("http.request", options || {});
      },
      get: function (url, options) {
        return send("http.request", Object.assign({}, options || {}, {
          url: url,
          method: "GET"
        }));
      },
      post: function (url, body, options) {
        return send("http.request", Object.assign({}, options || {}, {
          url: url,
          method: "POST",
          body: body == null ? "" : String(body)
        }));
      }
    }
  };

  window.__noxParse = async function () {
    var definition = window.__noxDefinition;
    if (!definition || typeof definition.parse !== "function") {
      throw new Error("插件没有提供 parse(ctx)");
    }
    // Native session deadlines also cover synchronous JS, before any promise
    // or JS timer could be created.
    return await definition.parse(ctx);
  };
})();
</script>
</body>
</html>
"""#
}
