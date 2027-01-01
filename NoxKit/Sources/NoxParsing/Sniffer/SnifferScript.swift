import Foundation
import WebKit


/// 把剪裁后的嗅探脚本包装成 `WKUserScript`。
public enum SnifferScript {
    public static let resourceName = "MediaSniffer"
    public static let resourceExtension = "js"

    /// 脚本随包分发（作为 Resources 加入 target），便于单独维护与替换
    public static func source() -> String {
        guard let url = Bundle.main.url(
            forResource: resourceName,
            withExtension: resourceExtension
        ) else {
            return ""
        }

        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    /// Main-frame injection binds candidates to a native-verified document.
    /// Same-origin child frames remain discoverable through the DOM scanner.
    /// - `atDocumentStart` 是为了尽早挂上 XHR / fetch 钩子，否则页面在
    ///   `documentEnd` 之前发出的 m3u8 请求会被漏掉（DOM 扫描不受影响，
    ///   它由脚本内部的 `DOMContentLoaded` / `load` / 定时器触发）。
    public static func userScript() -> WKUserScript? {
        let body = source()
        guard !body.isEmpty else { return nil }

        return WKUserScript(
            source: body,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
    }
}
