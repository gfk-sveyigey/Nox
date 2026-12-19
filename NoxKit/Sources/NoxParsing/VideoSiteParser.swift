import Foundation
import WebKit
import NoxCore


/// 单文件插件的声明信息，供详情页面展示。
public struct PluginDetails {
    public let apiVersion: Int
    public let minAppVersion: String?
    public let homepage: String?
    public let schemes: [String]
    public let pathPrefixes: [String]
    public let pathRegex: [String]
    public let requiredQueryKeys: [String]
    public let permissions: [String]
    public let network: [String]
}

/// 单个视频站点的解析规则。
///
/// 新增站点优先写 `.noxplugin`，由注册表自动发现；只有确实需要原生能力时
/// 才实现本协议并加入 `VideoSiteParserRegistry.makeParsers()`。
/// 两种方式都不需要改动 `VideoParser`、`VideoBrowserView` 等调用方。
@MainActor
public protocol VideoSiteParser: AnyObject {
    /// 稳定标识，用于持久化「站点开关」。
    /// 一经发布就不要改，否则用户已保存的开关状态会失效。
    var identifier: String { get }

    /// 匹配优先级：数值越大越先命中。通用 Sniffer 使用负数，永远垫底。
    var priority: Int { get }

    // 以下元数据只用于设置页展示。写成协议要求而不是单纯 extension 成员，
    // 这样通过 `any VideoSiteParser` 访问时也能拿到插件的真实实现。
    var isBundledPlugin: Bool { get }
    var isImportedPlugin: Bool { get }
    var pluginVersion: String? { get }
    var pluginAuthor: String? { get }
    var pluginDescription: String? { get }
    var pluginDetails: PluginDetails? { get }
    /// 网站主页域名，用于解析规则菜单。
    var websiteHosts: [String] { get }

    /// 站点展示名，用于设置页与调试提示
    var displayName: String { get }

    /// 是否由本解析器处理该地址（同时决定「解析视频」入口是否可用）
    func canHandle(_ url: URL) -> Bool

    /// 该地址是否落在本站点管辖范围内（只看域名，比 canHandle 宽）。
    ///
    /// canHandle 只对「可解析的具体页面」返回 true（例如 Pornhub 只认
    /// view_video.php），但站点的首页、列表页同样是站内页面 —— 这些页面
    /// 会回落到通用嗅探。视图层用本方法判断「是否站在某个已知站点上」，
    /// 从而避免站内页面同时出现「解析视频」与通用嗅探两个入口。
    func claimsHost(_ url: URL) -> Bool

    /// 在当前页面上抓取可下载的清晰度列表；失败时抛 `ParserError`
    func parse(page: WebPageContext) async throws -> [VideoVariant]
}

extension VideoSiteParser {
    /// 普通站点默认优先级；需要覆盖其它解析器的插件可在 manifest 里声明更高值。
    public var priority: Int { 0 }

    /// 是否是随 App 包分发、但由 `.noxplugin` 加载的插件。
    public var isBundledPlugin: Bool { false }

    /// 是否是用户从文件导入、存放在沙箱里的插件。
    public var isImportedPlugin: Bool { false }

    /// 插件版本；内置原生解析器为 nil。
    public var pluginVersion: String? { nil }

    /// 插件作者；内置原生解析器为 nil。
    public var pluginAuthor: String? { nil }

    /// 插件说明；内置原生解析器为 nil。
    public var pluginDescription: String? { nil }

    public var pluginDetails: PluginDetails? { nil }

    public var websiteHosts: [String] { [] }
}

extension WebPageContext {
    /// 默认退回同步执行；支持异步通道的实现（`WKWebPageContext`）会覆盖它。
    public func evaluateAsync(_ body: String, arguments: [String: Any] = [:]) async throws -> Any? {
        try await evaluate(body)
    }
}
