import SwiftUI
import UIKit
import WebKit
import NoxCore
import NoxParsing
import NoxDownload
import NoxState
import NoxBrowser

// MARK: - 行为

extension VideoBrowserView {
    // MARK: - 行为

    /// 让地址栏跟随 WebView 当前地址。
    ///
    /// 用户正在编辑地址时不覆盖（否则打字会被导航事件打断）。
    func syncAddress(with url: URL?) {
        guard !showingHome, !addressFocused, let url else { return }

        let text = url.absoluteString
        guard text != address else { return }
        address = text
    }

    func loadRequestedURLIfNeeded() {
        guard let url = requestedURL else { return }

        requestedURL = nil
        address = url.absoluteString
        parser.load(url)
        showingHome = false
    }

    func openAddress() {
        // 点击打开后收起键盘
        addressFocused = false

        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        if !text.contains("://") {
            text = "https://" + text
        }

        guard let url = URL(string: text), url.scheme == "https" else {
            errorMessage = L("请输入 HTTPS 地址。")
            return
        }

        address = url.absoluteString
        parser.load(url)
        showingHome = false
    }

    func parse() async { await performParse(forceRefresh: false) }
    func reparse() async { await performParse(forceRefresh: true) }

    private func performParse(forceRefresh: Bool) async {
        guard parser.canParseCurrentPage, !isParsing, !showingHome else { return }
        let generation = parser.documentID
        let run = UUID()
        parseRunID = run
        isParsing = true
        parseError = nil
        addressFocused = false
        let task = Task { @MainActor in try await parser.parseCurrentPage(forceRefresh: forceRefresh) }
        activeUIParseTask = task
        defer {
            if parseRunID == run { isParsing = false; activeUIParseTask = nil; parseRunID = nil }
        }
        do {
            let video = try await task.value
            guard parseRunID == run, parser.isCurrentDocument(generation),
                  video.sourceDocumentID == generation, !showingHome, !Task.isCancelled else { return }
            parsedVideo = video
        } catch is CancellationError { }
        catch {
            guard parseRunID == run, parser.isCurrentDocument(generation), !showingHome else { return }
            parsedVideo = nil
            parseError = error.localizedDescription
        }
    }

    func download(_ variant: VideoVariant) async {
        guard let parsedVideo, let generation = parsedVideo.sourceDocumentID,
              variant.sourceDocumentID == generation, parser.isCurrentDocument(generation),
              parsedVideo.variants.contains(where: { $0.id == variant.id }) else { return }
        prepareDownload(title: parsedVideo.title, variant: variant, referer: parsedVideo.pageURL,
                        documentID: generation, parserName: variant.metadata?.parserName)
    }

    func download(_ item: SnifferBridge.Item) {
        guard parser.isCurrentDocument(item.documentID), sniffer.items.contains(item), !showingHome else { return }
        showSniffer = false
        prepareDownload(title: item.displayTitle,
                        variant: VideoVariant(quality: item.qualityLabel, format: item.format, url: item.url,
                                              sourceDocumentID: item.documentID),
                        referer: parser.currentPageURL, documentID: item.documentID)
    }

    func prepareDownload(title: String, variant: VideoVariant, referer: URL?, documentID: UUID,
                         parserName: String? = nil) {
        guard parser.isCurrentDocument(documentID), !showingHome,
              let captureToken = CredentialCaptureFence.shared.captureToken() else { return }
        // Capture both generations before the first asynchronous credential read.
        let credentialGeneration = downloads.credentialGeneration
        var metadata = variant.metadata ?? DownloadMetadata()
        metadata.originalPageURL = referer
        metadata.parserName = metadata.parserName ?? parserName
        metadata.requestHeaders = nil
        metadata.requestContext = nil
        showParseSheet = false
        showSniffer = false
        Task { @MainActor in
            do {
                let context = try await parser.requestContext(for: [variant.url], documentID: documentID,
                                                              credentialGeneration: credentialGeneration,
                                                              includesSubresources: variant.format.lowercased() == "m3u8" || variant.url.pathExtension.lowercased() == "m3u8")
                guard isDownloadCurrent(documentID, token: captureToken, context: context) else { return }
                let suggested = downloads.suggestedFilename(title: title, quality: variant.quality, format: variant.format)
                try await Task.sleep(nanoseconds: 450_000_000)
                guard isDownloadCurrent(documentID, token: captureToken, context: context) else { return }
                var finalMetadata = metadata
                finalMetadata.requestContext = context
                queueDownload(DownloadRequest(title: title, variant: variant, referer: referer,
                                              documentID: documentID, captureToken: captureToken,
                                              requestContext: context, metadata: finalMetadata,
                                              fileExtension: (suggested as NSString).pathExtension,
                                              defaultFilename: suggested))
            } catch is CancellationError { }
            catch {
                guard parser.isCurrentDocument(documentID) else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    func download(_ request: BrowserDownloadRequest) {
        guard isDownloadCurrent(request.documentID, token: request.captureToken, context: request.requestContext) else { return }
        showParseSheet = false
        showSniffer = false
        let fileExtension = (request.filename as NSString).pathExtension
        let title = (request.filename as NSString).deletingPathExtension
        let variant = VideoVariant(quality: "网页下载", format: fileExtension, url: request.url,
                                   sourceDocumentID: request.documentID)
        let suggested = downloads.suggestedFilename(title: title, quality: variant.quality, format: variant.format,
                                                   filename: request.filename)
        Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 450_000_000) } catch { return }
            queueDownload(DownloadRequest(title: title, variant: variant, referer: request.referer,
                                          documentID: request.documentID, captureToken: request.captureToken,
                                          requestContext: request.requestContext, metadata: request.metadata,
                                          fileExtension: (suggested as NSString).pathExtension,
                                          defaultFilename: suggested))
        }
    }

    private func isDownloadCurrent(_ documentID: UUID, token: UUID, context: DownloadRequestContext) -> Bool {
        !showingHome && parser.isCurrentDocument(documentID) && CredentialCaptureFence.shared.isValid(token)
            && downloads.credentialGeneration == context.credentialGeneration
    }

    private func queueDownload(_ request: DownloadRequest) {
        guard isDownloadCurrent(request.documentID, token: request.captureToken, context: request.requestContext) else { return }
        queuedDownloadRequests.append(request)
        presentNextDownload()
    }

    func presentNextDownload() {
        guard pendingRequest == nil, !isFilenameDialogPresented else { return }
        queuedDownloadRequests.removeAll {
            !isDownloadCurrent($0.documentID, token: $0.captureToken, context: $0.requestContext)
        }
        guard !queuedDownloadRequests.isEmpty else { return }
        let request = queuedDownloadRequests.removeFirst()
        filenameInput = (request.defaultFilename as NSString).deletingPathExtension
        pendingRequest = request
        filenameRequestID = request.id
        isFilenameDialogPresented = true
    }

    func commit(_ request: DownloadRequest, useCustom: Bool) {
        guard filenameRequestID == request.id,
              isDownloadCurrent(request.documentID, token: request.captureToken, context: request.requestContext) else {
            pendingRequest = nil
            isFilenameDialogPresented = false
            return
        }
        filenameRequestID = nil
        var filename = request.defaultFilename
        if useCustom {
            let stem = Self.stem(from: filenameInput, stripping: request.fileExtension)
            if !stem.isEmpty { filename = "\(stem).\(request.fileExtension)" }
        }
        let chosenFilename = filename
        // Revalidate the live JS route after the filename alert. This catches
        // A→B→A even before a queued bridge notification reaches SwiftUI.
        Task { @MainActor in
            do {
                try await parser.validateDocument(request.documentID)
                guard isDownloadCurrent(request.documentID, token: request.captureToken,
                                        context: request.requestContext) else { return }
                let accepted = downloads.enqueue(title: request.title, variant: request.variant, referer: request.referer,
                                                 cookieHeader: nil, filename: chosenFilename, metadata: request.metadata,
                                                 requestContext: request.requestContext)
                if !accepted { errorMessage = L("请求已失效，请从当前网页重新选择下载。") }
            } catch is CancellationError { }
            catch { errorMessage = error.localizedDescription }
        }
        pendingRequest = nil
        isFilenameDialogPresented = false
    }

    /// 只剥掉「与固定扩展名完全一致」的尾缀。
    /// 不能按 `pathExtension` 通用剥离 —— 像 `S01.E02` 这种主名里的点会被误伤。
    static func stem(from text: String, stripping fileExtension: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fileExtension.isEmpty else { return trimmed }

        let suffix = "." + fileExtension

        if trimmed.lowercased().hasSuffix(suffix.lowercased()) {
            return String(trimmed.dropLast(suffix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return trimmed
    }
}
