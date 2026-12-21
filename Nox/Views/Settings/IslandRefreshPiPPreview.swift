import SwiftUI
import WebKit
import NoxCore
import NoxKeepAlive

/// A computed HTML media stream used only to test whether WebKit PiP refreshes
/// the system's Live Activity / Dynamic Island presentation.
struct IslandRefreshPiPPreview: UIViewRepresentable {
    let videoWidth: Int
    let videoHeight: Double
    let autoCloseDelay: Double
    @Binding var status: String

    func makeCoordinator() -> Coordinator {
        Coordinator(status: $status)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = true
        configuration.userContentController.add(context.coordinator, name: "islandPiP")

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.navigationDelegate = context.coordinator
        context.coordinator.videoWidth = videoWidth
        context.coordinator.videoHeight = videoHeight
        context.coordinator.autoCloseDelay = autoCloseDelay
        LogStore.shared.info("[islandRefresh.pip] 创建 WebView · width=\(videoWidth) height=\(videoHeight) autoClose=\(autoCloseDelay)s")
        webView.loadHTMLString(AuxiliaryPiPPage.html, baseURL: nil)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.status = $status
        guard context.coordinator.videoWidth != videoWidth ||
                context.coordinator.videoHeight != videoHeight ||
                context.coordinator.autoCloseDelay != autoCloseDelay else { return }
        context.coordinator.videoWidth = videoWidth
        context.coordinator.videoHeight = videoHeight
        context.coordinator.autoCloseDelay = autoCloseDelay
        context.coordinator.applySettings(to: webView)
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.evaluateJavaScript("window.dispose && window.dispose();")
        LogStore.shared.info("[islandRefresh.pip] 拆除 WebView")
        webView.stopLoading()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "islandPiP")
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var status: Binding<String>
        var videoWidth = 0
        var videoHeight = 0.0
        var autoCloseDelay = 1.0

        init(status: Binding<String>) {
            self.status = status
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "islandPiP" else { return }
            if let value = message.body as? String {
                LogStore.shared.info("[islandRefresh.pip] \(value)")
                status.wrappedValue = value
            } else if let payload = message.body as? [String: Any],
                      let diagnostic = payload["diagnostic"] as? String {
                LogStore.shared.info("[islandRefresh.pip] \(diagnostic)")
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            LogStore.shared.info("[islandRefresh.pip] 页面加载完成")
            applySettings(to: webView)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            LogStore.shared.error("[islandRefresh.pip] 页面加载失败 · \(error.localizedDescription)")
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            LogStore.shared.error("[islandRefresh.pip] 页面加载失败 · \(error.localizedDescription)")
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            LogStore.shared.error("[islandRefresh.pip] WebKit 内容进程已终止")
        }

        func applySettings(to webView: WKWebView) {
            LogStore.shared.info("[islandRefresh.pip] 应用设置 · width=\(videoWidth) height=\(videoHeight) autoClose=\(autoCloseDelay)s")
            webView.evaluateJavaScript("window.configurePiP && window.configurePiP(\(videoWidth), \(videoHeight), \(autoCloseDelay));") { _, error in
                if let error {
                    Task { @MainActor in
                        LogStore.shared.error("[islandRefresh.pip] 应用设置失败 · \(error.localizedDescription)")
                    }
                }
            }
        }
    }

}
