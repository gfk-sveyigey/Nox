import WebKit
import NoxCore

extension VideoParser {
    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        // This browser has one visible tab. Open target="_blank" and window.open
        // navigations in it, preserving the original request and its headers/body.
        if navigationAction.targetFrame == nil {
            LogStore.shared.info("browser · open new-window navigation in current page · \(navigationAction.request.url?.absoluteString ?? "unknown")")
            webView.load(navigationAction.request)
        }
        return nil
    }
}
