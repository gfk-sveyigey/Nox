import UIKit
import WebKit
import NoxCore

/// Keeps the WebKit media source attached independently of the settings screen.
@MainActor
final class AuxiliaryPictureInPicture: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    private var webView: WKWebView?
    private var startupTask: Task<Void, Never>?
    private var deadlineTask: Task<Void, Never>?
    private var onStarted: ((Bool) -> Void)?
    private var closesAfterStarting = false

    func start(closeAfterStarting: Bool, completion: @escaping (Bool) -> Void) {
        stop()
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .filter({ $0.activationState == .foregroundActive })
            .flatMap(\.windows).first(where: \.isKeyWindow) else {
            LogStore.shared.warning("[islandRefresh.pip] 自动启动失败 · 无前台宿主窗口")
            completion(false)
            return
        }
        closesAfterStarting = closeAfterStarting
        onStarted = completion
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.userContentController.add(self, name: "islandPiP")
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 160, height: 90), configuration: configuration)
        view.navigationDelegate = self
        view.isUserInteractionEnabled = false
        // Keep the media element in an attached, laid-out view beneath the app UI.
        window.insertSubview(view, at: 0)
        webView = view
        LogStore.shared.info("[islandRefresh.pip] 自动启动请求 · video=320x180 closeAfterStarting=\(closeAfterStarting)")
        view.loadHTMLString(AuxiliaryPiPPage.html, baseURL: nil)
        deadlineTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 12_000_000_000) }
            catch { return }
            guard let self, self.onStarted != nil else { return }
            self.fail("自动启动超时")
        }
    }

    func stop() {
        startupTask?.cancel()
        startupTask = nil
        deadlineTask?.cancel()
        deadlineTask = nil
        onStarted = nil
        guard let view = webView else { return }
        webView = nil
        view.navigationDelegate = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: "islandPiP")
        view.evaluateJavaScript("window.dispose && window.dispose();", completionHandler: nil)
        view.closeAllMediaPresentations(completionHandler: {})
        view.removeFromSuperview()
    }

    private func fail(_ reason: String) {
        LogStore.shared.warning("[islandRefresh.pip] \(reason)")
        let completion = onStarted
        stop()
        completion?(false)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        webView.evaluateJavaScript("window.configurePiP(320, 180, \(closesAfterStarting ? 0 : -1)); true;") { [weak self, weak webView] _, error in
            Task { @MainActor in
                guard let self, let webView, self.webView === webView else { return }
                if let error {
                    self.fail("自动配置失败 · \(error.localizedDescription)")
                    return
                }
                self.waitForVideo(in: webView)
            }
        }
    }

    private func waitForVideo(in view: WKWebView) {
        startupTask?.cancel()
        startupTask = Task { [weak self, weak view] in
            guard let self, let view else { return }
            do {
                for _ in 0..<80 {
                    guard self.webView === view, self.onStarted != nil else { return }
                    let ready = try await view.evaluateJavaScript("window.isPiPVideoReady()") as? Bool ?? false
                    if ready {
                        _ = try await view.evaluateJavaScript("window.startPiP(); true;")
                        try await Task.sleep(nanoseconds: 10_000_000_000)
                        guard self.webView === view, self.onStarted != nil else { return }
                        self.fail("未收到辅助 PiP 进入确认")
                        return
                    }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                self.fail("自动视频源未就绪")
            } catch is CancellationError {
                return
            } catch {
                guard self.webView === view else { return }
                self.fail("自动启动失败 · \(error.localizedDescription)")
            }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === webView else { return }
        if let text = message.body as? String {
            LogStore.shared.info("[islandRefresh.pip] [auto] \(text)")
            return
        }
        guard let payload = message.body as? [String: Any] else { return }
        if let diagnostic = payload["diagnostic"] as? String {
            LogStore.shared.info("[islandRefresh.pip] [auto] \(diagnostic)")
        }
        switch payload["event"] as? String {
        case "started":
            startupTask?.cancel()
            startupTask = nil
            deadlineTask?.cancel()
            deadlineTask = nil
            let completion = onStarted
            onStarted = nil
            // Leave the JS event handler before starting native PiP or tearing down WebKit.
            Task { @MainActor in completion?(true) }
        case "closed":
            if onStarted != nil {
                fail("辅助 PiP 未完成启动")
            } else {
                stop()
            }
        default:
            break
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView else { return }
        fail("页面加载失败 · \(error.localizedDescription)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView else { return }
        fail("页面加载失败 · \(error.localizedDescription)")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        fail("WebKit 内容进程已终止")
    }
}
