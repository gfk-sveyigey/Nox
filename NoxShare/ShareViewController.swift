import UIKit
import UniformTypeIdentifiers

/// 从系统分享面板接收网页链接或插件文件。
///
/// 插件逐件持久暂存并尝试交给 App Group；宿主成功导入回执才允许清理。
/// Share extension 不能保证自动唤起 App，失败时展示手动进入与导出路径。
final class ShareViewController: UIViewController {
    private enum SharedPayload {
        case web(URL)
        case plugin([Data])
        /// 分享的是文件，但后缀不是 `.nxp`。
        case invalidFile
        /// 看起来是插件文件，但没能读取内容。
        case unreadablePlugin
    }

    /// 与宿主 App 的 Info.plist / 插件文件类型保持一致。
    private static let pluginTypeIdentifier = "com.aholic.nox.plugin"

    private let spinner = UIActivityIndicatorView(style: .medium)
    private let statusLabel = UILabel()

    private var hasStarted = false
    private var hasFinished = false
    private var transferURLs: [URL] = []
    private var transferResults: [URL: String] = [:]
    private var acknowledgedTransfers = Set<URL>()
    private var unreadableProviders: [Int: String] = [:]
    private var loadedProviderIndices = Set<Int>()
    private var receiptTask: Task<Void, Never>?
    private let actionsStack = UIStackView()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        spinner.startAnimating()
        statusLabel.text = NSLocalizedString("正在读取分享内容…", comment: "Reading share")
        statusLabel.font = .preferredFont(forTextStyle: .body)
        statusLabel.textColor = .label
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0
        actionsStack.axis = .vertical
        actionsStack.spacing = 10
        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let content = UIStackView(arrangedSubviews: [spinner, statusLabel, actionsStack])
        content.axis = .vertical
        content.spacing = 16
        content.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        scroll.addSubview(content)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            content.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 32),
            content.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            content.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 24),
            content.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -24),
            content.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -48)
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)

        guard !hasStarted else {
            refreshReceipts()
            return
        }
        hasStarted = true

        // 读取附件 / 打开宿主 App 都可能卡住。加一个总超时，避免扩展一直
        // 停在「正在打开 Nox…」，让用户至少能看到失败提示。
        var didResolve = false
        func resolve(_ payload: SharedPayload?) {
            guard !didResolve else { return }
            didResolve = true

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard let payload else {
                    NSLog("NoxShare: payload timeout or unreadable")
                    self.showFailure()
                    return
                }

                switch payload {
                case .web(let url):
                    self.openHostApp(with: url)
                case .plugin(let data):
                    self.importAndOpenHostApp(data)
                case .invalidFile:
                    self.showFailure(
                        message: NSLocalizedString(
                            "这个文件不是 Nox 插件。请分享 .nxp 插件文件，或网页链接。",
                            comment: "Share extension non-plugin file"
                        )
                    )
                case .unreadablePlugin:
                    self.showPluginFailure()
                }
            }
        }

        loadSharedPayload { payload in
            resolve(payload)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
            resolve(nil)
        }
    }

    private func loadSharedPayload(completion: @escaping (SharedPayload?) -> Void) {
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
            .flatMap { $0.attachments ?? [] }
        NSLog(
            "NoxShare: %ld attachment(s) %@",
            providers.count,
            providers.map(\.registeredTypeIdentifiers).description
        )
        loadPluginData(from: providers) { [weak self] data in
            DispatchQueue.main.async {
                guard let self else { return }

                if let data {
                    NSLog("NoxShare: plugin payloads %ld", data.count)
                    completion(.plugin(data))
                    return
                }

                // 明确分享的是文件时，不再把它当网页链接解析，
                // 否则只会得到含糊的“未能读取网页链接”。
                switch self.sharedFileKind(providers) {
                case .plugin?:
                    completion(.unreadablePlugin)
                    return
                case .other?:
                    completion(.invalidFile)
                    return
                case nil:
                    break
                }

                self.loadSharedPageURL { url in
                    completion(url.map(SharedPayload.web))
                }
            }
        }
    }

    /// 分享面板可能把 `.nxp` 提供成文件 URL、自定义 UTI 或纯文本。
    /// 只按文件名或提供方声明运输；内容检查和安装属于宿主导入域。
    private func loadPluginData(from providers: [NSItemProvider], completion: @escaping ([Data]?) -> Void) {
        let candidates = providers.enumerated().filter { !loadedProviderIndices.contains($0.offset) }
        guard !candidates.isEmpty else { completion(nil); return }
        var results: [Int: Data] = [:]
        var remaining = candidates.count
        for (index, provider) in candidates {
            var resolved = false
            // Collection and timeout resolution are serialized on the main
            // queue. A stalled provider cannot discard other readable items.
            func resolve(_ data: Data?) {
                DispatchQueue.main.async {
                    guard !resolved else { return }
                    resolved = true
                    if let data {
                        results[index] = data
                        self.loadedProviderIndices.insert(index)
                        self.unreadableProviders.removeValue(forKey: index)
                    } else if provider.hasItemConformingToTypeIdentifier(Self.pluginTypeIdentifier)
                        || provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                        || self.isPluginName(provider.suggestedName) {
                        self.unreadableProviders[index] = provider.suggestedName ?? "附件 \(index + 1)"
                    }
                    remaining -= 1
                    if remaining == 0 {
                        let ordered = results.keys.sorted().compactMap { results[$0] }
                        completion(ordered.isEmpty ? nil : ordered)
                    }
                }
            }
            let types = [Self.pluginTypeIdentifier, UTType.fileURL.identifier, UTType.data.identifier, UTType.plainText.identifier].filter { provider.hasItemConformingToTypeIdentifier($0) }
            func attempt(_ i: Int) {
                guard i < types.count else {
                    self.loadFileRepresentationData(from: provider, completion: resolve)
                    return
                }
                provider.loadItem(forTypeIdentifier: types[i], options: nil) { [weak self] item, _ in
                    guard let self else { resolve(nil); return }
                    if let item, let data = self.pluginData(from: item, provider: provider) { resolve(data) }
                    else { attempt(i + 1) }
                }
            }
            attempt(0)
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { resolve(nil) }
        }
    }

    /// 一些文件提供方（iCloud Drive、第三方网盘）只通过
    /// `loadFileRepresentation` 提供实际文件内容。
    private func loadFileRepresentationData(
        from provider: NSItemProvider,
        completion: @escaping (Data?) -> Void
    ) {
        guard
            provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                || provider.hasItemConformingToTypeIdentifier(Self.pluginTypeIdentifier)
        else {
            completion(nil)
            return
        }

        let typeIdentifier = provider.hasItemConformingToTypeIdentifier(Self.pluginTypeIdentifier)
            ? Self.pluginTypeIdentifier
            : UTType.data.identifier

        provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { [weak self] url, error in
            if let error {
                NSLog(
                    "NoxShare: loadFileRepresentation failed: %@",
                    error.localizedDescription
                )
            }
            guard let self, let url, let data = self.fileData(at: url) else {
                completion(nil)
                return
            }
            // 临时副本不一定保留原文件名，优先使用提供方声明。
            guard provider.hasItemConformingToTypeIdentifier(Self.pluginTypeIdentifier) || self.isPluginName(provider.suggestedName) || self.isPluginName(url.lastPathComponent) else {
                completion(nil)
                return
            }
            completion(data)
        }
    }

    private func pluginData(from item: Any, provider: NSItemProvider) -> Data? {
        let declaredPlugin = provider.hasItemConformingToTypeIdentifier(
            Self.pluginTypeIdentifier
        )
        let namedPlugin = isPluginName(provider.suggestedName)

        if let url = fileURL(from: item) {
            // 插件判定以文件后缀为准；只有系统或提供方明确标注了
            // 自定义 UTI 时才允许没有扩展名的文件。
            guard
                declaredPlugin || namedPlugin || isPluginName(url.lastPathComponent)
            else {
                return nil
            }
            return fileData(at: url)
        }

        guard let data = data(from: item) else { return nil }
        guard declaredPlugin || namedPlugin else {
            return nil
        }
        return data
    }

    private enum SharedFileKind {
        case plugin
        case other
    }

    /// 判断分享内容里是否包含文件附件。
    ///
    /// 只在提供方明确给出 `public.file-url` 时才认定是“文件”，避免把
    /// 网页链接的 suggestedName（例如 example.com）误判成文件。
    private func sharedFileKind(_ providers: [NSItemProvider]) -> SharedFileKind? {
        if providers.contains(where: {
            $0.hasItemConformingToTypeIdentifier(Self.pluginTypeIdentifier) || isPluginName($0.suggestedName)
        }) { return .plugin }
        for provider in providers
        where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            if let name = provider.suggestedName, isPluginName(name) {
                return .plugin
            }
            // 文件名丢失时无法按后缀判断，按插件读取失败处理更贴近实际。
            if provider.suggestedName == nil {
                return .plugin
            }
            return .other
        }
        return nil
    }

    private func fileURL(from item: Any) -> URL? {
        if let url = item as? URL {
            return url.isFileURL ? url : nil
        }
        if let url = item as? NSURL {
            let value = url as URL
            return value.isFileURL ? value : nil
        }
        if let data = item as? Data,
           let value = String(data: data, encoding: .utf8),
           let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
           url.isFileURL {
            return url
        }
        if let value = item as? String,
           let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
           url.isFileURL {
            return url
        }
        return nil
    }

    private func data(from item: Any) -> Data? {
        if let data = item as? Data {
            return data
        }
        if let text = item as? String {
            return text.data(using: .utf8)
        }
        if let text = item as? NSAttributedString {
            return text.string.data(using: .utf8)
        }
        return nil
    }

    private func isPluginName(_ name: String?) -> Bool {
        name?.lowercased().hasSuffix(".nxp") == true
    }

    private func fileData(at url: URL) -> Data? {
        guard url.isFileURL else { return nil }

        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }

        // iCloud Drive / 第三方文件提供方可能只给了占位文件，先请求下载。
        let status = try? url.resourceValues(
            forKeys: [.ubiquitousItemDownloadingStatusKey]
        ).ubiquitousItemDownloadingStatus
        if status != nil, status != .current {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            for _ in 0..<20 {
                let current = try? url.resourceValues(
                    forKeys: [.ubiquitousItemDownloadingStatusKey]
                ).ubiquitousItemDownloadingStatus
                if current == .current { break }
                Thread.sleep(forTimeInterval: 0.1)
            }
        }

        var coordinationError: NSError?
        var data: Data?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) {
            data = try? Data(contentsOf: $0)
        }
        if let coordinationError {
            NSLog(
                "NoxShare: read %@ failed: %@",
                url.lastPathComponent,
                coordinationError.localizedDescription
            )
        }
        return data
    }

    private func loadSharedPageURL(completion: @escaping (URL?) -> Void) {
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
            .flatMap { $0.attachments ?? [] }

        let urlProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.url.identifier)
        }
        loadFirstItem(from: urlProviders, typeIdentifier: UTType.url.identifier) { [weak self] item in
            if let item, let url = self?.webURL(from: item) {
                completion(url)
                return
            }

            let textProviders = providers.filter {
                $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
            }
            self?.loadFirstItem(
                from: textProviders,
                typeIdentifier: UTType.plainText.identifier
            ) { textItem in
                guard let textItem, let url = self?.webURL(from: textItem) else {
                    completion(nil)
                    return
                }
                completion(url)
            }
        }
    }

    private func loadFirstItem(
        from providers: [NSItemProvider],
        typeIdentifier: String,
        index: Int = 0,
        completion: @escaping (Any?) -> Void
    ) {
        guard index < providers.count else {
            completion(nil)
            return
        }

        providers[index].loadItem(forTypeIdentifier: typeIdentifier, options: nil) { [weak self] item, _ in
            if let item {
                completion(item)
            } else {
                self?.loadFirstItem(
                    from: providers,
                    typeIdentifier: typeIdentifier,
                    index: index + 1,
                    completion: completion
                )
            }
        }
    }

    private func webURL(from item: Any) -> URL? {
        if let url = item as? URL {
            return normalizedWebURL(url.absoluteString)
        }

        if let url = item as? NSURL {
            return normalizedWebURL(url.absoluteString ?? "")
        }

        if let text = item as? String {
            return webURL(fromText: text)
        }

        if let text = item as? NSAttributedString {
            return webURL(fromText: text.string)
        }

        if let data = item as? Data,
           let text = String(data: data, encoding: .utf8) {
            return webURL(fromText: text)
        }

        return nil
    }

    private func webURL(fromText text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let direct = normalizedWebURL(trimmed) {
            return direct
        }

        guard let detector = try? NSDataDetector(
            types: NSTextCheckingResult.CheckingType.link.rawValue
        ) else {
            return nil
        }

        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        guard let match = detector.firstMatch(in: trimmed, options: [], range: range),
              let url = match.url
        else {
            return nil
        }

        return normalizedWebURL(url.absoluteString)
    }

    private func normalizedWebURL(_ rawValue: String) -> URL? {
        var value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty,
              value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        else {
            return nil
        }

        if !value.contains("://") {
            // 避免把普通文本或 javascript: 之类的内容当成网址。
            guard !value.contains(":"), value.contains(".") else { return nil }
            value = "https://" + value
        }

        guard var components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty
        else {
            return nil
        }

        components.scheme = scheme
        return components.url
    }

    private func openHostApp(with pageURL: URL) {
        var components = URLComponents()
        components.scheme = "nox"
        components.host = "open"
        components.queryItems = [
            URLQueryItem(name: "url", value: pageURL.absoluteString)
        ]

        guard let noxURL = components.url else {
            showFailure(copying: pageURL)
            return
        }

        requestHostOpen(noxURL) { [weak self] accepted in
            self?.showFailure(
                title: accepted ? NSLocalizedString("打开请求已提交", comment: "URL request accepted") : nil,
                message: NSLocalizedString("分享扩展无法保证自动打开 Nox。链接已复制；请手动打开 Nox 并粘贴，或点重试。", comment: "Manual web handoff"),
                copying: pageURL
            )
        }
    }

    // MARK: - Durable per-item plugin transport

    private func importAndOpenHostApp(_ data: [Data]) {
        for (index, bytes) in data.enumerated() {
            do {
                _ = try SharedPluginInbox.stageForRetry(bytes)
            } catch {
                // Preserve bytes in memory too if persistent staging itself failed.
                unstagedPayloads.append((index + 1, bytes))
            }
        }
        transferURLs = SharedPluginInbox.pendingRetryURLs()
        attemptTransfers()
    }

    private var unstagedPayloads: [(Int, Data)] = []

    private func attemptTransfers() {
        let retrying = unstagedPayloads
        unstagedPayloads.removeAll()
        for (index, bytes) in retrying {
            do { _ = try SharedPluginInbox.stageForRetry(bytes) }
            catch { unstagedPayloads.append((index, bytes)) }
        }
        transferURLs = SharedPluginInbox.pendingRetryURLs()
        refreshReceipts()
        for url in transferURLs where !acknowledgedTransfers.contains(url) {
            do {
                let bytes = try Data(contentsOf: url)
                guard let identity = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { continue }
                _ = try SharedPluginInbox.store(bytes, identity: identity)
                transferResults[url] = NSLocalizedString("已保存，等待 Nox 确认导入", comment: "Waiting for host receipt")
            } catch {
                transferResults[url] = NSLocalizedString("共享保存失败；原内容已保留，可重试或导出", comment: "Retained transport failure")
                NSLog("NoxShare: transfer %@ failed: %@", url.lastPathComponent, error.localizedDescription)
            }
        }
        showTransferStatus()
        guard transferURLs.contains(where: { !acknowledgedTransfers.contains($0) }),
              SharedPluginInbox.directoryURL != nil, let url = URL(string: "nox://import-plugin") else { return }
        requestHostOpen(url) { [weak self] _ in
            // Even a true result is only a URL-open result, never an import receipt.
            self?.showTransferStatus()
            self?.observeReceiptsBriefly()
        }
    }

    private func refreshReceipts() {
        for url in transferURLs where SharedPluginInbox.hostAcknowledged(url) {
            acknowledgedTransfers.insert(url)
            transferResults[url] = NSLocalizedString("Nox 已确认导入", comment: "Host acknowledged import")
            do { try SharedPluginInbox.removeAcknowledgedRetry(url) }
            catch { NSLog("NoxShare: acknowledged retry cleanup failed: %@", error.localizedDescription) }
        }
        if !transferURLs.isEmpty { showTransferStatus() }
    }

    private func observeReceiptsBriefly() {
        receiptTask?.cancel()
        receiptTask = Task { @MainActor [weak self] in
            for _ in 0..<10 {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, !self.hasFinished else { return }
                self.refreshReceipts()
            }
        }
    }

    private func showTransferStatus() {
        spinner.stopAnimating()
        statusLabel.isHidden = false
        let results = transferURLs.enumerated().map { index, url in
            "插件 \(index + 1)：\(transferResults[url] ?? NSLocalizedString("内容已保留，尚未交付", comment: "Retained pending bytes"))"
        }
        let unsaved = unstagedPayloads.map { "附件 \($0.0)：本地保存失败，bytes 仍在本次分享中，可重试或导出" }
        statusLabel.text = (results + unsaved + [
            unreadableProviders.isEmpty ? "" : "以下附件未能读取，请返回来源或重新读取：" + unreadableProviders.keys.sorted().compactMap { unreadableProviders[$0] }.joined(separator: "、"),
            unstagedPayloads.isEmpty ? "" : "有 \(unstagedPayloads.count) 个附件尚未持久保存，请先重试或导出。",
            NSLocalizedString("请手动打开 Nox，在导入提示中确认；未确认的内容会保留，您也可以导出全部待处理插件后从 Nox 手动导入。", comment: "Manual plugin handoff")
        ]).filter { !$0.isEmpty }.joined(separator: "\n")
        actionsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        addAction("重试保存并请求打开 Nox") { [weak self] in self?.attemptTransfers() }
        if !unreadableProviders.isEmpty {
            addAction("重新读取分享附件") { [weak self] in
                guard let self else { return }
                self.unreadableProviders.removeAll()
                self.loadSharedPayload { payload in
                    if let payload, case .plugin(let bytes) = payload { self.importAndOpenHostApp(bytes) }
                    else { self.showTransferStatus() }
                }
            }
        }
        addAction("导出待处理插件文件…") { [weak self] in self?.exportPendingTransfers() }
        addAction(unstagedPayloads.isEmpty ? "完成（保留未确认内容）" : "返回分享来源（未保存内容将丢失）") { [weak self] in
            self?.finish()
        }
    }

    private func addAction(_ title: String, action: @escaping () -> Void) {
        let button = UIButton(type: .system)
        button.setTitle(NSLocalizedString(title, comment: "Share transport action"), for: .normal)
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        actionsStack.addArrangedSubview(button)
    }

    private func exportPendingTransfers() {
        // Export every pending item, including bytes whose first write failed.
        var urls = SharedPluginInbox.pendingRetryURLs()
        for (index, bytes) in unstagedPayloads {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("NoxPlugin-\(index)-\(UUID().uuidString).nxp")
            do { try bytes.write(to: url, options: .atomic); urls.append(url) }
            catch {
                statusLabel.text = (statusLabel.text ?? "") + "\n附件 \(index)：导出暂存失败，请重试或返回来源重新分享。"
                NSLog("NoxShare: export staging failed: %@", error.localizedDescription)
            }
        }
        guard !urls.isEmpty else { return }
        // Copying to a user-chosen location does not acknowledge host installation.
        present(UIDocumentPickerViewController(forExporting: urls, asCopy: true), animated: true)
    }

    /// This is the extension-safe API. Apple's documented supported iOS extension
    /// points are Today and iMessage; Share callers must expect false or no result.
    private func requestHostOpen(_ url: URL, completion: @escaping (Bool) -> Void) {
        guard let extensionContext else { completion(false); return }
        var resolved = false
        func resolve(_ accepted: Bool) {
            guard !resolved else { return }
            resolved = true
            completion(accepted)
        }
        extensionContext.open(url) { accepted in
            DispatchQueue.main.async { resolve(accepted) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { resolve(false) }
    }

    private func showPluginFailure() {
        showFailure(message: NSLocalizedString("插件读取失败。请从来源重新分享 .nxp 文件，或在 Nox 设置中手动导入。", comment: "Plugin read failure"))
    }

    private func showFailure(title: String? = nil, message: String? = nil, copying pageURL: URL? = nil) {
        guard !hasFinished else { return }
        spinner.stopAnimating()
        statusLabel.isHidden = true
        if let pageURL { UIPasteboard.general.string = pageURL.absoluteString }
        let alert = UIAlertController(
            title: title ?? NSLocalizedString("请手动打开 Nox", comment: "Manual open title"),
            message: message ?? NSLocalizedString("未能读取分享链接。请返回来源重试，或打开 Nox 后粘贴网页地址。", comment: "Unreadable share"),
            preferredStyle: .alert
        )
        if let pageURL {
            alert.addAction(UIAlertAction(title: NSLocalizedString("重试", comment: "Retry URL"), style: .default) { [weak self] _ in
                self?.openHostApp(with: pageURL)
            })
        }
        alert.addAction(UIAlertAction(title: NSLocalizedString("完成", comment: "Finish share"), style: .cancel) { [weak self] _ in self?.finish() })
        present(alert, animated: true)
    }

    private func finish() {
        guard !hasFinished else { return }
        hasFinished = true
        receiptTask?.cancel()
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}
