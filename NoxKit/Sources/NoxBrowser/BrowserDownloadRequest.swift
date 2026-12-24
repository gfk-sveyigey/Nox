import Foundation
import WebKit
import UniformTypeIdentifiers
import NoxCore
import NoxParsing

/// A replayable webpage download handed to the app's download queue.
public struct BrowserDownloadRequest {
    public let url: URL
    public let filename: String
    public let referer: URL?
    public let cookieHeader: String?
    public let metadata: DownloadMetadata
}

struct BrowserDownloadContext {
    let referer: URL?
    let webView: WKWebView
    let download: WKDownload
}

extension VideoParser {
    public func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        accept(download, from: webView)
    }

    public func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        accept(download, from: webView)
    }

    private func accept(_ download: WKDownload, from webView: WKWebView) {
        let request = download.originalRequest
        let refererHeader = request?.value(forHTTPHeaderField: "Referer")
        let referer = refererHeader.flatMap { URL(string: $0) } ?? webView.url
        pendingWebDownloads[ObjectIdentifier(download)] = BrowserDownloadContext(referer: referer, webView: webView, download: download)
        download.delegate = self
        restorePageAfterDownload()
    }

    public func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        let key = ObjectIdentifier(download)
        guard let context = pendingWebDownloads.removeValue(forKey: key) else {
            completionHandler(nil)
            return
        }
        let referer = context.referer
        let request = download.originalRequest
        // Nox's resumable, segmented transfer engine replays HTTP GET requests.
        // Cancel WebKit's transfer before handing it off, so it cannot save a second copy.
        completionHandler(nil)
        guard let url = response.url,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              (request?.httpMethod ?? "GET").uppercased() == "GET" else {
            downloadErrors.send(L("此下载由网页临时数据或表单生成，暂时无法加入下载队列。请使用网页提供的直接下载链接。"))
            return
        }
        var filename = suggestedFilename.replacingOccurrences(of: "\\", with: "/")
            .components(separatedBy: "/").last ?? ""
        if filename.isEmpty || filename == "." || filename == ".." { filename = "download" }
        if (filename as NSString).pathExtension.isEmpty {
            let fileExtension = response.mimeType.flatMap { UTType(mimeType: $0)?.preferredFilenameExtension } ?? "bin"
            filename += "." + fileExtension
        }
        var metadata = DownloadMetadata()
        metadata.originalPageURL = referer
        metadata.allowsHTMLResponse = response.mimeType?.lowercased() == "text/html"
        var headers = request?.allHTTPHeaderFields ?? [:]
        let originalURL = request?.url
        let sameOrigin = originalURL?.scheme == url.scheme && originalURL?.host == url.host && originalURL?.port == url.port
        headers = headers.filter { name, _ in
            let name = name.lowercased()
            return ["accept", "accept-language", "user-agent"].contains(name) ||
                (sameOrigin && name == "authorization")
        }
        if !headers.keys.contains(where: { $0.lowercased() == "user-agent" }),
           let userAgent = context.webView.customUserAgent {
            headers["User-Agent"] = userAgent
        }
        // Keep arbitrary downloads on the generic file path, including .m3u8 files.
        metadata.isWebpageDownload = true
        metadata.requestHeaders = headers
        let finalFilename = filename
        let finalMetadata = metadata
        Task {
            let cookieHeader = await WKWebPageContext(webView: context.webView).cookieHeader(matching: url)
            LogStore.shared.info("web download handed to queue · filename=\(finalFilename)")
            downloadRequests.send(BrowserDownloadRequest(
                url: url, filename: finalFilename, referer: referer,
                cookieHeader: cookieHeader, metadata: finalMetadata
            ))
        }
    }

    public func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard pendingWebDownloads.removeValue(forKey: ObjectIdentifier(download)) != nil else { return }
        downloadErrors.send(String(format: L("网页下载失败：%@"), error.localizedDescription))
    }
}
