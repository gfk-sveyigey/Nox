import Combine
import Foundation
import UIKit
import NoxCore
import NoxActivity

/// 统一接收系统交给 App 的 URL。
///
/// App 使用自定义的 `NoxSceneDelegate`：冷启动的 URL 来自
/// `connectionOptions`、热启动来自 `scene(_:openURLContexts:)`；
/// `ContentView` 的 `.onOpenURL` 仍保留为额外入口。所有来源都汇入这里。
///
/// 文件 URL 不能只依赖 `ContentView` 的 `pendingURL`：冷启动时系统可能在
/// SwiftUI 首次渲染前就送达文件，此时直接弹 Alert 会被系统丢弃，看起来就是
/// 「跳转到 Nox 但没有导入」。因此文件先进入队列，等界面就绪且 App 在前台
/// 后再交给导入协调器。网页链接仍通过 `pendingURL` 驱动浏览器跳转。
@MainActor
final class IncomingURLCenter: ObservableObject {
    static let shared = IncomingURLCenter()

    @Published private(set) var pendingURL: URL?

    private var recentURLs: [String: Date] = [:]
    private var deferredURLs: [URL] = []
    private var isUIReady = false
    private var deferredFileURLs: [URL] = []
    private var deferredFileErrors: [Error] = []
    private let applicationIsActive: @MainActor () -> Bool

    init(applicationIsActive: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .active }) {
        self.applicationIsActive = applicationIsActive
    }

    func submit(_ url: URL, source: String = "app") {
        LogStore.shared.info("incoming url (\(source)): \(Self.describe(url))")

        if url.isFileURL {
            enqueueFileImport(url)
            return
        }

        let key = url.absoluteString
        let now = Date()
        recentURLs = recentURLs.filter { now.timeIntervalSince($0.value) < 2 }
        if recentURLs[key] != nil {
            LogStore.shared.info("incoming url duplicate ignored (\(source))")
            return
        }

        recentURLs[key] = now
        if pendingURL == nil {
            pendingURL = url
        } else if !deferredURLs.contains(url) {
            deferredURLs.append(url)
        }
    }

    /// 只在仍是同一个 URL 时清空，避免把紧接着到达的新 URL 一起吞掉。
    func consume(_ url: URL) {
        guard pendingURL == url else { return }
        pendingURL = nil
        // Publish each queued link on its own turn so SwiftUI observes it.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingURL == nil, !self.deferredURLs.isEmpty else { return }
            self.pendingURL = self.deferredURLs.removeFirst()
        }
    }

    /// `ContentView` 首次渲染完成后调用。此前的文件打开先排队，
    /// 确保 `.alert` 已经挂到视图树上。
    func markUIReady() {
        isUIReady = true
        // 等当前渲染周期结束，确保 `.alert(item:)` 已经挂到视图树上。
        DispatchQueue.main.async { [weak self] in
            self?.deliverDeferredFileImports()
        }
    }

    /// scene 回到前台时补一次：文件可能在 App 仍处于后台时送达。
    func sceneDidBecomeActive() {
        deliverDeferredFileImports()
    }

    private func enqueueFileImport(_ url: URL) {
        do {
            let managedURL = try SharedPluginInbox.stageIncomingFile(at: url)
            guard !deferredFileURLs.contains(managedURL) else { return }
            deferredFileURLs.append(managedURL)
        } catch PluginTransferStore.TransferError.alreadyImported {
            LogStore.shared.info("duplicate file event already acknowledged: \(url.lastPathComponent)")
            return
        } catch {
            // Never hand an external source to a cleanup-owning importer. A
            // failed copy is reported and can be retried from Files.
            LogStore.shared.warning("file open staging failed: \(error.localizedDescription)")
            deferredFileErrors.append(error)
        }
        LogStore.shared.info("file open queued: \(url.lastPathComponent)")
        deliverDeferredFileImports()
    }

    private func deliverDeferredFileImports() {
        guard
            isUIReady,
            applicationIsActive()
        else { return }

        if deferredFileURLs.isEmpty, let error = deferredFileErrors.first,
           PluginImportCoordinator.shared.prompt == nil {
            deferredFileErrors.removeFirst()
            PluginImportCoordinator.shared.report(error)
            return
        }

        let urls = deferredFileURLs
        deferredFileURLs.removeAll()
        LogStore.shared.info("delivering \(urls.count) queued file open(s)")
        for url in urls {
            PluginImportCoordinator.shared.handleOpenURL(url)
        }
    }

    private static func describe(_ url: URL) -> String {
        if url.isFileURL {
            return "file \(url.lastPathComponent)"
        }

        let text = url.absoluteString
        return text.count > 160 ? String(text.prefix(160)) + "…" : text
    }
}
