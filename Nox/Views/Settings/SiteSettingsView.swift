import SwiftUI
import UIKit
import WebKit
import NoxCore
import NoxKeepAlive
import NoxParsing
import NoxDownload
import NoxState


struct SiteSettingsView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var pluginImport: PluginImportCoordinator
    @ObservedObject var localization = LocalizationManager.shared
    @ObservedObject var registry = VideoSiteParserRegistry.shared

    @State private var editMode: EditMode = .inactive
    @State private var actionError: String?
    @State private var pendingDeleteID: String?
    @State private var pendingDeleteName = ""
    @State private var pendingDeleteIsBundled = false
    @State private var showDeleteConfirmation = false
    @State private var selectedPlugin: SiteRow?
    /// 连续点击标题十次可以恢复默认隐藏的包内插件。
    @State private var titleTapCount = 0
    @State private var lastTitleTap = Date.distantPast
    @State private var showRestoreBundledAlert = false

    var body: some View {
        Form {
            Section {
                ForEach(rows) { row in
                    rowView(row)
                        .contextMenu { contextMenu(for: row) }
                        .moveDisabled(row.isFixed)
                }
                .onMove { source, destination in
                    registry.move(fromOffsets: source, toOffset: destination)
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(
                        editMode.isEditing
                            ? L("拖动右侧手柄调整顺序；越靠前优先级越高，通用 Sniffer 固定最后。")
                            : L("越靠前优先级越高，通用 Sniffer 固定最后。")
                    )

                    if !editMode.isEditing {
                        Text(L("长按条目可导出或删除插件。"))
                    }
                }
            }
        }
        .environment(\.editMode, $editMode)
        .navigationTitle(L("解析规则"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Button(action: handleTitleTap) {
                    Text(L("解析规则"))
                        .font(.headline)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isHeader)
            }
            ToolbarItem(placement: .topBarTrailing) {
                trailingToolbar
            }
        }
        .alert(
            L("操作失败"),
            isPresented: Binding(
                get: { actionError != nil },
                set: { if !$0 { actionError = nil } }
            )
        ) {
            Button(L("确定"), role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
        .alert(
            String(format: L("删除 %@？"), pendingDeleteName),
            isPresented: $showDeleteConfirmation
        ) {
            Button(L("删除插件"), role: .destructive) {
                deletePendingPlugin()
            }
            Button(L("取消"), role: .cancel) {}
        } message: {
            Text(
                pendingDeleteIsBundled
                    ? L("这是随 App 分发的内置插件；确认后只会从本机解析规则中移除，之后不会再出现。")
                    : L("只删除本机上的插件文件；如果包内有同 id 插件，也不会再恢复。")
            )
        }
        .sheet(item: $selectedPlugin) { row in
            pluginDetailsSheet(for: row)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .alert(L("恢复内置插件"), isPresented: $showRestoreBundledAlert) {
            Button(L("恢复")) {
                PluginStore.shared.restoreBundledPlugins()
                registry.reload()
            }
            Button(L("取消"), role: .cancel) {}
        } message: {
            Text(L("恢复后会重新显示随 App 分发的单文件插件。"))
        }
    }

    /// 标题十连击：每次点击间隔超过 2 秒就重新计数。
    private func handleTitleTap() {
        let now = Date()
        if now.timeIntervalSince(lastTitleTap) > 2 {
            titleTapCount = 0
        }
        lastTitleTap = now
        titleTapCount += 1

        guard titleTapCount >= 10 else { return }
        titleTapCount = 0
        showRestoreBundledAlert = true
    }

    @ViewBuilder
    private var trailingToolbar: some View {
        if editMode.isEditing {
            Button(L("完成")) {
                withAnimation(.easeInOut(duration: 0.2)) {
                    editMode = .inactive
                }
            }
        } else {
            Menu {
                Button {
                    openPluginImporter()
                } label: {
                    Label(L("导入插件"), systemImage: "square.and.arrow.down")
                }

                Button {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        pluginImport.retryPendingInboxPlugins()
                    }
                } label: {
                    Label(L("重试待导入插件"), systemImage: "arrow.clockwise")
                }
                .disabled(pluginImport.isImporting || pluginImport.prompt != nil)

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        editMode = .active
                    }
                } label: {
                    Label(L("调整顺序"), systemImage: "arrow.up.arrow.down")
                }

                Divider()

                Button {
                    registry.restoreDefaultOrder()
                } label: {
                    Label(L("恢复默认顺序"), systemImage: "arrow.counterclockwise")
                }
                .disabled(registry.parsers.count < 2)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityLabel(L("解析规则操作"))
        }
    }

    /// 从菜单里直接 present 会和菜单的收起动画抢同一个 presentation。
    /// 等菜单退场后再由最上层控制器呈现系统文档选择器。
    private func openPluginImporter() {
        let coordinator = pluginImport
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            PluginDocumentPicker.shared.present(
                onPick: { urls in
                    coordinator.importFiles(urls)
                },
                onCancel: {}
            )
        }
    }

    @ViewBuilder
    private func rowView(_ row: SiteRow) -> some View {
        if editMode.isEditing {
            // 排序态只保留拖动手柄，隐藏开关，避免误触改变启用状态。
            rowLabel(row)
        } else {
            Toggle(isOn: siteBinding(for: row.id)) {
                rowLabel(row)
            }
        }
    }

    private func rowLabel(_ row: SiteRow) -> some View {
        HStack(spacing: 10) {
            Image(systemName: row.systemImage)
                .foregroundStyle(row.iconColor)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 3) {
                Text(row.title)
                    .lineLimit(1)
                Text(row.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private func contextMenu(for row: SiteRow) -> some View {
        if !row.isFixed, !row.websiteHosts.isEmpty {
            ForEach(row.websiteHosts, id: \.self) { host in
                Button {
                    NotificationCenter.default.post(
                        name: .noxOpenWebsite,
                        object: URL(string: "https://\(host)")
                    )
                } label: {
                    Label(host, systemImage: "safari")
                }
            }
            Divider()
        }

        if row.isPlugin {
            Button {
                exportPlugin(row)
            } label: {
                Label(L("导出插件"), systemImage: "square.and.arrow.up")
            }

            Button(role: .destructive) {
                pendingDeleteID = row.id
                pendingDeleteName = row.title
                pendingDeleteIsBundled = row.isBundled
                showDeleteConfirmation = true
            } label: {
                Label(L("删除插件"), systemImage: "trash")
            }

            Divider()
        }

        Button {
            selectedPlugin = row
        } label: {
            Label(L("查看插件详情"), systemImage: "info.circle")
        }

        Button {
            UIPasteboard.general.string = row.id
        } label: {
            Label(L("复制插件 ID"), systemImage: "doc.on.doc")
        }
    }

    private func pluginDetailsSheet(for row: SiteRow) -> some View {
        NavigationStack {
            Form {
                Section(L("基本信息")) {
                    detailField(L("名称"), value: row.title)
                    detailField(L("插件 ID"), value: row.id)
                    detailField(L("来源"), value: row.isPlugin
                        ? (row.isBundled ? L("内置插件") : L("导入插件"))
                        : L("内置解析器"))
                    detailField(L("状态"), value: appState.isSiteEnabled(row.id) ? L("已启用") : L("已停用"))
                    detailField(L("版本"), value: row.version)
                    detailField(L("作者"), value: row.author)
                    detailField(L("说明"), value: row.description)
                    detailField(L("优先级"), value: String(row.priority))
                    if let details = row.details {
                        detailField(L("API 版本"), value: String(details.apiVersion))
                        detailField(L("最低 App 版本"), value: details.minAppVersion)
                        detailField(L("主页"), value: details.homepage)
                    }
                }
                Section(L("匹配规则")) {
                    detailField(L("域名"), value: row.websiteHosts.joined(separator: "\n"))
                    if let details = row.details {
                        detailField(L("协议"), value: details.schemes.joined(separator: "\n"))
                        detailField(L("路径前缀"), value: details.pathPrefixes.joined(separator: "\n"))
                        detailField(L("路径正则"), value: details.pathRegex.joined(separator: "\n"))
                        detailField(L("必需查询参数"), value: details.requiredQueryKeys.joined(separator: "\n"))
                    }
                }
                if let details = row.details {
                    Section(L("权限")) {
                        detailField(L("能力权限"), value: details.permissions.isEmpty ? L("无") : details.permissions.joined(separator: "\n"))
                        detailField(L("网络允许列表"), value: details.network.isEmpty ? L("无") : details.network.joined(separator: "\n"))
                    }
                }
            }
            .navigationTitle(L("插件详情"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        selectedPlugin = nil
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel(L("关闭"))
                }
            }
        }
    }

    @ViewBuilder
    private func detailField(_ title: String, value: String?) -> some View {
        if let value, !value.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(value)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func siteBinding(for identifier: String) -> Binding<Bool> {
        Binding(
            get: { appState.isSiteEnabled(identifier) },
            set: { appState.setSite(identifier, enabled: $0) }
        )
    }

    private func exportPlugin(_ row: SiteRow) {
        guard let url = PluginStore.shared.exportURL(for: row.id) else {
            actionError = L("无法导出该插件文件。")
            return
        }

        // 等长按菜单的收起动画开始后再弹分享面板，避免 UIKit 报
        // "presenting while a presentation is in progress"。
        DispatchQueue.main.async {
            // 直接分享实际的 .nxp 文件 URL，由系统展示文件预览和分享操作。
            SharePresenter.present(items: [url])
        }
    }

    private func deletePendingPlugin() {
        guard let identifier = pendingDeleteID else { return }
        pendingDeleteID = nil

        do {
            try PluginStore.shared.removePlugin(identifier: identifier)
            registry.reload()
            // 删除后清掉禁用状态；包内同 id 插件会一起隐藏，不会重新出现。
            appState.setSite(identifier, enabled: true)
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// 把解析器列表转成可 `ForEach` 的简单结构。
    private var rows: [SiteRow] {
        registry.parsers.map { parser in
            let fixed = parser.identifier == SnifferSite.identifier
            let info = rowPresentation(for: parser, fixed: fixed)
            return SiteRow(
                id: parser.identifier,
                title: parser.displayName,
                subtitle: info.subtitle,
                systemImage: info.systemImage,
                isPlugin: parser.isImportedPlugin || parser.isBundledPlugin,
                isBundled: parser.isBundledPlugin,
                isFixed: fixed,
                websiteHosts: fixed ? [] : parser.websiteHosts,
                version: parser.pluginVersion,
                author: parser.pluginAuthor,
                description: parser.pluginDescription,
                priority: parser.priority,
                details: parser.pluginDetails
            )
        }
    }

    private func rowPresentation(
        for parser: VideoSiteParser,
        fixed: Bool
    ) -> (subtitle: String, systemImage: String) {
        if fixed {
            return (L("内置通用嗅探"), "dot.radiowaves.left.and.right")
        }

        // 所有单文件 .nxp 都按插件展示。小字优先显示版本号和
        // description；两者都缺失时才回落到来源说明，避免出现空行。
        if parser.isImportedPlugin || parser.isBundledPlugin {
            var parts: [String] = []
            if let version = parser.pluginVersion, !version.isEmpty {
                parts.append("v\(version)")
            }
            if let description = parser.pluginDescription, !description.isEmpty {
                parts.append(description)
            }

            let subtitle = parts.isEmpty
                ? (parser.isImportedPlugin
                    ? L("已导入单文件插件")
                    : L("内置单文件插件"))
                : parts.joined(separator: " · ")

            return (subtitle, parser.isBundledPlugin ? "puzzlepiece.extension.fill" : "puzzlepiece.extension")
        }

        return (L("内置解析器"), "bolt.horizontal.circle")
    }

    private struct SiteRow: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let systemImage: String
        let isPlugin: Bool
        let isBundled: Bool
        let isFixed: Bool
        let websiteHosts: [String]
        let version: String?
        let author: String?
        let description: String?
        let priority: Int
        let details: PluginDetails?

        var iconColor: Color {
            if isFixed { return .teal }
            if isPlugin { return isBundled ? .purple : .blue }
            return .orange
        }
    }
}
