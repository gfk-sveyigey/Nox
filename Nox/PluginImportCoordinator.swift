import Combine
import Foundation
import UIKit
import NoxCore
import NoxParsing

/// Every imported executable, including a new identifier, needs explicit trust.
@MainActor
final class PluginImportCoordinator: ObservableObject {
    static let shared = PluginImportCoordinator()

    struct Notice: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    struct ImportConfirmation: Identifiable {
        typealias Item = PluginImportReview.Item
        let review: PluginImportReview
        let id: UUID
        @MainActor var items: [Item] { review.items }
        let failures: [String]
        let message: String
        let title = L("信任并导入插件")
        let confirmButtonTitle = L("信任并导入")

        // Capture the review identity on its actor for nonisolated Identifiable reads.
        @MainActor
        init(review: PluginImportReview, failures: [String], message: String) {
            self.review = review
            self.id = review.id
            self.failures = failures
            self.message = message
        }
    }

    enum Prompt: Identifiable {
        case notice(Notice)
        case confirmation(ImportConfirmation)
        var id: UUID {
            switch self {
            case .notice(let value): return value.id
            case .confirmation(let value): return value.id
            }
        }
    }

    @Published var prompt: Prompt?
    @Published private(set) var isImporting = false
    private var pendingConfirmationID: UUID?
    private let scanState = PluginImportScanState()
    private var recentlyOpenedPaths: [String: Date] = [:]
    private var queuedImportURLs: [URL] = []
    private var ownedTemporaryFiles = Set<URL>()
    private init() {}

    func handleOpenURL(_ url: URL) {
        guard url.isFileURL else { return }
        let path = url.standardizedFileURL.path
        let now = Date()
        recentlyOpenedPaths = recentlyOpenedPaths.filter { now.timeIntervalSince($0.value) < 5 }
        if let last = recentlyOpenedPaths[path], now.timeIntervalSince(last) < 5 { return }
        recentlyOpenedPaths[path] = now
        guard scanState.claimAutomatic(url) else { return }
        importFiles([url])
    }

    func importSharedPlugin(_ data: Data) {
        guard !data.isEmpty else { reportSharedPluginFailure(); return }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("shared-\(UUID().uuidString).nxp")
        do {
            try data.write(to: url, options: .atomic)
            ownedTemporaryFiles.insert(url)
            importFiles([url])
        } catch { report(error) }
    }

    func updateScenePhase(isActive: Bool, isBackground: Bool) {
        scanState.updateScenePhase(isActive: isActive, isBackground: isBackground)
    }

    func importPendingInboxPluginsIfNeeded() { scanInboxes(manual: false) }
    func retryPendingInboxPlugins() { scanInboxes(manual: true) }

    /// Repeated cold-start/foreground scans must respect cancellation in this round.
    private func scanInboxes(manual: Bool) {
        guard !isImporting, prompt == nil else { return }
        let inbox = DownloadStorage.documentsDirectory.appendingPathComponent("Inbox", isDirectory: true)
        let documents = (try? FileManager.default.contentsOfDirectory(
            at: inbox, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
        )) ?? []
        let regular = documents.filter {
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
        let available = regular + SharedPluginInbox.pendingPluginURLs()
        let pending = manual ? scanState.explicitlyRetry(available) : available.filter { scanState.claimAutomatic($0) }
        if !pending.isEmpty { importFiles(pending.sorted { $0.path < $1.path }) }
        else if manual {
            setNotice(title: L("插件导入"), message: L("没有找到待导入的插件，请重新分享。"))
        }
    }

    func importPendingSharedPlugins() {
        let pending = SharedPluginInbox.pendingPluginURLs()
        guard !pending.isEmpty else {
            if prompt == nil {
                setNotice(title: L("插件导入失败"), message: L("没有找到待导入的插件，请重新分享。"))
            }
            return
        }
        let eligible = pending.filter { scanState.claimAutomatic($0) }
        if !eligible.isEmpty { importFiles(eligible) }
    }

    func reportSharedPluginFailure() {
        setNotice(title: L("插件导入失败"), message: L("分享的插件数据无法读取，请重新分享。"))
    }

    func importFiles(_ urls: [URL]) {
        if prompt != nil || isImporting || pendingConfirmationID != nil {
            for url in urls where !queuedImportURLs.contains(url) {
                // A duplicate callback for the active confirmation must not enqueue it again.
                if case .confirmation(let active) = prompt,
                   active.items.contains(where: { $0.url.standardizedFileURL == url.standardizedFileURL }) { continue }
                queuedImportURLs.append(url)
            }
            return
        }
        guard !urls.isEmpty else {
            setNotice(title: L("插件导入失败"), message: L("无法读取所选文件，请重试。"))
            return
        }
        var items: [ImportConfirmation.Item] = []
        var failures: [String] = []
        var seen = Set<String>()
        for source in urls {
            guard seen.insert(source.standardizedFileURL.path).inserted else { continue }
            do {
                // Stable managed bytes survive the external provider and cancellation.
                // Documents/Inbox is already an app-owned system copy; PluginStore
                // removes that copy only after a successful installation.
                let url: URL
                if SharedPluginInbox.contains(source) || Self.isDocumentsInboxCopy(source) {
                    url = source
                } else {
                    url = try SharedPluginInbox.stageIncomingFile(at: source)
                    if ownedTemporaryFiles.remove(source) != nil {
                        try? FileManager.default.removeItem(at: source)
                    }
                }
                scanState.deferUntilNextRound(source)
                scanState.deferUntilNextRound(url)
                let inspection = try PluginStore.shared.inspect(from: url)
                let sourceName = SharedPluginInbox.contains(source)
                    ? L("共享或待导入收件箱：") + source.lastPathComponent
                    : source.lastPathComponent
                items.append(.init(url: url, sourceName: sourceName, inspection: inspection))
            } catch {
                // Never acknowledge or delete an unreadable/unapproved source.
                failures.append("\(source.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        guard !items.isEmpty else {
            setNotice(title: L("插件导入失败"), message: failures.joined(separator: "\n"))
            return
        }
        let confirmation = ImportConfirmation(
            review: PluginImportReview(items: items), failures: failures,
            message: Self.confirmationMessage(items: items, failures: failures)
        )
        pendingConfirmationID = confirmation.id
        prompt = .confirmation(confirmation)
    }

    /// SwiftUI can clear prompt before invoking the button; retain the exact approval ID.
    func confirmImport(_ confirmation: ImportConfirmation) {
        guard pendingConfirmationID == confirmation.id else { return }
        pendingConfirmationID = nil
        prompt = nil
        isImporting = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.performImport(confirmation.review, failures: confirmation.failures)
        }
    }

    func cancelImport(_ confirmation: ImportConfirmation) {
        guard pendingConfirmationID == confirmation.id else { return }
        pendingConfirmationID = nil
        confirmation.review.cancel()
        prompt = nil
        // Retain every managed source for the next foreground/manual retry.
        drainQueuedImports()
    }

    func dismissNotice(_ notice: Notice) {
        if case .notice(let current) = prompt, current.id == notice.id { prompt = nil }
        drainQueuedImports()
    }

    func report(_ error: Error) {
        setNotice(title: L("插件导入失败"), message: error.localizedDescription)
    }

    private func performImport(_ review: PluginImportReview, failures initialFailures: [String]) {
        var failures = initialFailures
        var summaries: [String] = []
        var succeeded = 0
        for outcome in review.installAfterConfirmation() {
            switch outcome.result {
            case .success(let result):
                succeeded += 1
                summaries.append("\(result.name) \(result.version)")
                if SharedPluginInbox.contains(outcome.url) {
                    do { try SharedPluginInbox.acknowledgeImported(outcome.url) }
                    catch {
                        failures.append("\(outcome.url.lastPathComponent)：" + L("已安装，但收件文件未能清理，下次可重试。"))
                    }
                }
            case .failure(let error):
                failures.append("\(outcome.url.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        if succeeded > 0 { VideoSiteParserRegistry.shared.reload() }
        isImporting = false
        let title = failures.isEmpty ? L("插件已导入") : (succeeded == 0 ? L("插件导入失败") : L("部分插件未导入"))
        setNotice(title: title, message: (summaries + failures).joined(separator: "\n"))
    }

    private func setNotice(title: String, message: String) {
        prompt = .notice(Notice(title: title, message: message))
    }

    private func drainQueuedImports() {
        guard prompt == nil, !isImporting, pendingConfirmationID == nil, !queuedImportURLs.isEmpty else { return }
        let next = queuedImportURLs
        queuedImportURLs.removeAll()
        importFiles(next)
    }

    private static func confirmationMessage(items: [ImportConfirmation.Item], failures: [String]) -> String {
        var blocks = [L("插件可执行代码。发布者身份未经验证；文件格式加密不代表签名或可信认证。仅导入您信任的来源。")]
        for item in items {
            let info = item.inspection
            var lines = [
                "\(info.name) (\(info.id)) · \(info.version)",
                L("来源文件：") + item.sourceName,
                L("自报作者（未验证）：") + (info.author ?? L("未提供")),
                L("适用站点：") + info.websiteHosts.joined(separator: ", "),
                L("能力：") + (info.permissions.isEmpty ? L("无") : info.permissions.joined(separator: ", ")),
                L("网络范围：") + (info.network.isEmpty ? L("无") : info.network.joined(separator: ", "))
            ]
            if info.permissions.contains("page.eval") {
                lines.append(L("page.eval 可读取当前网页内容及脚本可见凭证，并以网页登录身份执行操作或发起网络请求；网页执行不受原生 HTTP 网络范围限制。"))
            }
            if info.permissions.contains("cookies") {
                lines.append(L("cookies 可读取当前授权页面同源且适用的 Cookie；不授权其它站点。"))
            }
            if let previous = info.existingVersion {
                lines.append(L("替换已有版本：") + previous + " → " + info.version)
                if let old = info.previousPermissions, old != info.permissions {
                    lines.append(L("权限变化：") + old.joined(separator: ", ") + " → " + info.permissions.joined(separator: ", "))
                }
                if let old = info.previousNetwork, old != info.network {
                    lines.append(L("网络范围变化：") + old.joined(separator: ", ") + " → " + info.network.joined(separator: ", "))
                }
            }
            blocks.append(lines.joined(separator: "\n"))
        }
        blocks.append(contentsOf: failures)
        return blocks.joined(separator: "\n\n")
    }

    private static func isDocumentsInboxCopy(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let directory = DownloadStorage.documentsDirectory.appendingPathComponent("Inbox", isDirectory: true)
            .resolvingSymlinksInPath().standardizedFileURL.path + "/"
        return url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(directory)
    }
}
