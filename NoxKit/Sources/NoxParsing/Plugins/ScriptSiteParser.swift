import Foundation
import NoxCore


/// 插件文件来源。
enum PluginOrigin: Equatable {
    case bundled
    case imported
}


/// 把单文件 `.nxp` 适配成现有的 `VideoSiteParser`。
@MainActor
final class ScriptSiteParser: VideoSiteParser {
    private let package: PluginPackage
    private let origin: PluginOrigin
    private let deadlines: PluginRuntime.Deadlines
    private lazy var runtime = PluginRuntime(
        manifest: package.manifest,
        source: package.source,
        deadlines: deadlines
    )

    init(package: PluginPackage, origin: PluginOrigin, deadlines: PluginRuntime.Deadlines = .init()) {
        self.package = package
        self.origin = origin
        self.deadlines = deadlines
    }

    var identifier: String { package.manifest.id }
    var displayName: String { package.manifest.displayName }
    var priority: Int { package.manifest.effectivePriority }

    var isBundledPlugin: Bool { origin == .bundled }
    var isImportedPlugin: Bool { origin == .imported }
    var pluginVersion: String? { package.manifest.version }
    var pluginAuthor: String? { package.manifest.author }
    var pluginDescription: String? { package.manifest.description }
    var websiteHosts: [String] { package.manifest.match.hosts }

    var pluginDetails: PluginDetails? {
        let manifest = package.manifest
        let configuredSchemes = manifest.match.schemes ?? []
        return PluginDetails(
            apiVersion: manifest.apiVersion,
            minAppVersion: manifest.minAppVersion,
            homepage: manifest.homepage,
            schemes: configuredSchemes.isEmpty ? ["https"] : configuredSchemes,
            pathPrefixes: manifest.match.pathPrefixes ?? [],
            pathRegex: manifest.match.pathRegex ?? [],
            requiredQueryKeys: manifest.match.requiredQueryKeys ?? [],
            permissions: manifest.permissions,
            network: manifest.network ?? []
        )
    }

    func canHandle(_ url: URL) -> Bool {
        package.manifest.canHandle(url)
    }

    func claimsHost(_ url: URL) -> Bool {
        package.manifest.claimsHost(url)
    }

    func parse(page: WebPageContext) async throws -> [VideoVariant] {
        do {
            return try await runtime.parse(page: page)
        } catch {
            LogStore.shared.error(
                "plugin \(identifier) parse failed: \(error.localizedDescription)"
            )
            throw error
        }
    }
}
