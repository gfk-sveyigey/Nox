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
    public let documentID: UUID
    public let captureToken: UUID
    public let requestContext: DownloadRequestContext
    public let metadata: DownloadMetadata
}

struct BrowserDownloadContext {
    let referer: URL?
    let webView: WKWebView
    let download: WKDownload
    let documentID: UUID
}

extension VideoParser {
    public func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        accept(download, from: webView)
    }

    public func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        accept(download, from: webView)
    }

    private func accept(_ download: WKDownload, from webView: WKWebView) {
        let referer = webView.url
        pendingWebDownloads[ObjectIdentifier(download)] = BrowserDownloadContext(referer: referer, webView: webView, download: download, documentID: documentID)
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
        // Only an explicit safe header set is replayed. Authorization/Origin/Cookie
        // from the navigation request never become generic download headers.
        let headers = (request?.allHTTPHeaderFields ?? [:]).filter {
            ["accept", "accept-language", "user-agent"].contains($0.key.lowercased())
        }
        metadata.isWebpageDownload = true
        metadata.requestHeaders = nil
        let finalFilename = filename
        let initialMetadata = metadata
        guard let fence = CredentialCaptureFence.shared.captureToken(),
              let credentialGeneration = credentialGenerationProvider?() else { return }
        Task { @MainActor [weak self] in
            guard let self, self.documentID == context.documentID,
                  self.browserWebView === context.webView else { return }
            do {
                _ = try await self.synchronizeDocument()
                let generation = self.documentID
                guard CredentialCaptureFence.shared.isValid(fence),
                      self.credentialGenerationProvider?() == credentialGeneration else { return }
                let origins = DownloadRequestContext.origin(of: url).map { [$0] } ?? []
                let requestContext = try await self.requestContext(for: [url], documentID: generation,
                    credentialGeneration: credentialGeneration, cookieOrigins: origins, requestHeaders: headers)
                guard self.isCurrentDocument(generation), CredentialCaptureFence.shared.isValid(fence),
                      self.credentialGenerationProvider?() == credentialGeneration else { return }
                var metadata = initialMetadata
                metadata.requestContext = requestContext
                self.downloadRequests.send(BrowserDownloadRequest(
                    url: url, filename: finalFilename, referer: referer, documentID: generation,
                    captureToken: fence, requestContext: requestContext, metadata: metadata
                ))
            } catch is CancellationError { }
            catch { self.downloadErrors.send(error.localizedDescription) }
        }
    }

    public func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard pendingWebDownloads.removeValue(forKey: ObjectIdentifier(download)) != nil else { return }
        downloadErrors.send(String(format: L("网页下载失败：%@"), error.localizedDescription))
    }
}
