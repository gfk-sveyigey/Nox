import SwiftUI
import UIKit
import UserNotifications
import NoxCore
import NoxDownload
import NoxKeepAlive

/// App 入口。
///
/// 这里刻意使用 UIKit 的 App / Scene 生命周期，而不是 `SwiftUI.App`：
/// `SwiftUI.App` 不暴露 SceneDelegate，冷启动时系统交给 scene 的
/// `connectionOptions`（用其他 App 打开 Nox、分享扩展回传的 `nox://…`）
/// 没有稳定的接收点，`.onOpenURL` 和 `application(_:open:)` 都可能收不到。
/// 自己持有 SceneDelegate 后，冷启动与热启动的 URL 都能拿到。
@main
@MainActor
final class NoxAppDelegate: UIResponder, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // 少数系统版本仍会把冷启动 URL 放在 launchOptions 里。
        if let url = launchOptions?[.url] as? URL {
            IncomingURLCenter.shared.submit(url, source: "launch")
        }

        // 允许完成提醒在 App 前台时也显示。
        UNUserNotificationCenter.current().delegate = NoxNotificationDelegate.shared

        // 预备首次持续处理工作的确切 handler；每项新工作使用独立 identifier。
        ContinuedProcessingBridge.registerIfNeeded()
        // 所有 BGTaskScheduler identifier 也必须在启动完成前注册。
        BackgroundRecovery.shared.register()
        return true
    }

    /// 后台 URLSession 的事件已全部交给代理，通知系统可以结束本次后台唤醒。
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        BackgroundSessionEvents.shared.store(
            identifier: identifier,
            handler: completionHandler
        )
        // A background session wake need not create a scene. Store the system
        // handler before constructing the engine, which can deliver events immediately.
        AppServices.shared.reconnectBackgroundSession(identifier: identifier)
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        // 冷启动时 URL 就挂在这里，先收下来再交给统一的入口中心。
        for context in options.urlContexts {
            IncomingURLCenter.shared.submit(context.url, source: "connect")
        }

        let configuration = UISceneConfiguration(
            name: "Default Configuration",
            sessionRole: connectingSceneSession.role
        )
        configuration.delegateClass = NoxSceneDelegate.self
        return configuration
    }

    /// 兼容不使用 scene 的少数调用路径。
    func application(
        _ application: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        IncomingURLCenter.shared.submit(url, source: "delegate")
        return true
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        IncomingURLCenter.shared.sceneDidBecomeActive()
    }

    func application(
        _ application: UIApplication,
        continue userActivity: NSUserActivity,
        restorationHandler: @escaping ([UIUserActivityRestoring]?) -> Void
    ) -> Bool {
        if let url = userActivity.webpageURL {
            IncomingURLCenter.shared.submit(url, source: "user-activity")
            return true
        }
        return false
    }
}

@MainActor
final class NoxSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }

        LogStore.shared.info("scene connect · \(connectionOptions.urlContexts.count) url(s)")
        for context in connectionOptions.urlContexts {
            IncomingURLCenter.shared.submit(context.url, source: "scene")
        }

        let hosting = UIHostingController(rootView: NoxRootView())
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        self.window = window

        // 品牌标记直接挂在窗口最上层：铺满顶部安全区，内容垂直居中，
        // 正好落在灵动岛硬件下方，正常不可见，只在截图 / 多任务缩放时露出。
        let brand = UnderIslandBrandView()
        brand.translatesAutoresizingMaskIntoConstraints = false
        window.addSubview(brand)
        NSLayoutConstraint.activate([
            brand.topAnchor.constraint(equalTo: window.topAnchor),
            brand.leadingAnchor.constraint(equalTo: window.leadingAnchor),
            brand.trailingAnchor.constraint(equalTo: window.trailingAnchor),
            brand.bottomAnchor.constraint(equalTo: window.safeAreaLayoutGuide.topAnchor)
        ])
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        LogStore.shared.info("scene open · \(URLContexts.count) url(s)")
        for context in URLContexts {
            IncomingURLCenter.shared.submit(context.url, source: "scene-open")
        }
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        IncomingURLCenter.shared.sceneDidBecomeActive()
    }

    func scene(
        _ scene: UIScene,
        continue userActivity: NSUserActivity
    ) {
        if let url = userActivity.webpageURL {
            IncomingURLCenter.shared.submit(url, source: "scene-activity")
        }
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        let manager = AppServices.shared.downloadManager
        BackgroundRecovery.shared.schedule(hasActiveDownloads: manager.hasActiveDownloads)
    }
}

/// 根视图：观察语言变化，让 `.locale`（日期 / 数字格式）跟着刷新。
struct NoxRootView: View {
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        ContentView()
            .environment(\.locale, localization.locale)
    }
}


/// 本地通知在前台时的展示策略。
///
/// 系统默认只在后台展示本地通知；下载完成时用户很可能正在 App 里，
/// 所以显式允许横幅和声音。
private final class NoxNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NoxNotificationDelegate()

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let showInForeground = UserDefaults.standard.object(
            forKey: "Nox.foregroundNotificationsEnabled"
        ) as? Bool ?? true
        completionHandler(showInForeground ? [.banner, .sound, .list] : [])
    }
}
