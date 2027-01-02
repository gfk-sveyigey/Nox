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
#if DEBUG
    private var passiveDiagnostics: PluginRuntime.PassiveDiagnostics?
    private weak var diagnosticRuntime: PluginRuntime?
    private lazy var runtime: PluginRuntime = {
        let value = PluginRuntime(manifest: package.manifest, source: package.source, deadlines: deadlines)
        if let diagnostic = passiveDiagnostics {
            value.setPassiveDiagnosticSink(runtime: diagnostic.runtime, adapter: diagnostic.adapter,
                                           callOffset: diagnostic.callOffset, diagnostic.sink)
        }
        diagnosticRuntime = value
        return value
    }()
#else
    private lazy var runtime = PluginRuntime(
        manifest: package.manifest,
        source: package.source,
        deadlines: deadlines
    )
#endif

    func setPassiveDiagnosticSink(_ sink: (@MainActor (PluginRuntime.PassiveDiagnosticEvent) -> Void)?) {
#if DEBUG
        passiveDiagnostics?.deactivate()
        passiveDiagnostics = sink.map { PluginRuntime.PassiveDiagnostics(runtime: 1, adapter: 1,
                                                                         callOffset: 0, sink: $0) }
        // This weak slot never evaluates the lazy runtime merely to enable/disable tracing.
        diagnosticRuntime?.setPassiveDiagnosticSink(runtime: 1, adapter: 1, sink)
#endif
    }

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
#if DEBUG
        let diagnostic = passiveDiagnostics
        let call = diagnostic?.beginCall()
        diagnostic?.record("adapter.parse.enter", call: call)
        defer { diagnostic?.record("adapter.parse.exit", call: call) }
#endif
        do {
            return try await runtime.parse(page: page)
        } catch {
#if DEBUG
            diagnostic?.record("adapter.log.begin", call: call, error: error)
#endif
            LogStore.shared.error(
                "plugin \(identifier) parse failed: \(error.localizedDescription)"
            )
#if DEBUG
            diagnostic?.record("adapter.log.end", call: call)
            diagnostic?.record("adapter.rethrow", call: call)
#endif
            throw error
        }
    }
}
