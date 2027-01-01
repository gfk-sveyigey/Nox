import Foundation
import WebKit
import NoxParsing

@MainActor
final class PageURLBridge: NSObject, WKScriptMessageHandler {
    static let handlerName = "noxPageURL"
    var isCurrentWebView: ((WKWebView) -> Bool)?
    var onStateChange: ((PageBridgeState, WKWebView) -> Void)?
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.handlerName, message.frameInfo.isMainFrame,
              let source = message.webView, isCurrentWebView?(source) == true,
              let frameURL = message.frameInfo.request.url, let actualURL = source.url,
              BrowserOrigin.isSame(frameURL, actualURL),
              let state = PageBridgeState(object: message.body), state.url == actualURL else { return }
        onStateChange?(state, source)
    }
}

@MainActor
final class PageLoadingBridge: NSObject, WKScriptMessageHandler {
    static let handlerName = "noxPageLoading"
    var isCurrentWebView: ((WKWebView) -> Bool)?
    var onLoadingChange: ((Bool) -> Void)?
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.handlerName, message.frameInfo.isMainFrame,
              let source = message.webView, isCurrentWebView?(source) == true,
              let frameURL = message.frameInfo.request.url, let actual = source.url,
              BrowserOrigin.isSame(frameURL, actual),
              let body = message.body as? [String: Any],
              let state = PageBridgeState(object: body["state"]), state.url == actual,
              let loading = body["loading"] as? Bool else { return }
        Task { @MainActor [weak self, weak source] in
            guard let self, let source, self.isCurrentWebView?(source) == true else { return }
            let raw = try? await source.evaluateJavaScript("window.__noxPageState && window.__noxPageState()")
            guard self.isCurrentWebView?(source) == true, PageBridgeState(object: raw) == state,
                  source.url == state.url else { return }
            self.onLoadingChange?(loading)
        }
    }
}
