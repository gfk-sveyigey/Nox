import SwiftUI
import UIKit
import WebKit
import NoxCore
import NoxKeepAlive
import NoxParsing
import NoxDownload
import NoxState

struct KeepAliveSettingsView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var localization = LocalizationManager.shared
    @ObservedObject var manager: DownloadManager
    @AppStorage("Nox.islandRefreshVideoWidth") private var islandRefreshVideoWidth = 320.0
    @AppStorage("Nox.islandRefreshVideoHeight") private var islandRefreshVideoHeight = 180.0
    @AppStorage("Nox.islandRefreshPiPAutoCloseDelay") private var islandRefreshPiPAutoCloseDelay = 1.0
    @State private var islandRefreshPiPStatus = ""

    init(manager: DownloadManager) {
        _manager = ObservedObject(wrappedValue: manager)
    }

    var body: some View {
        Form {
            Section {
                SettingsPickerRow(
                    title: L("后台方式"),
                    selection: Binding(
                        get: { appState.keepAliveMode },
                        set: { manager.setKeepAliveMode($0) }
                    ),
                    options: KeepAliveMode.allCases.filter(\.isAvailable).map {
                        SettingsPickerOption(value: $0, title: $0.title)
                    }
                )

                if appState.keepAliveMode == .continuedProcessing {
                    Toggle(isOn: Binding(
                        get: { appState.customLiveActivityDuringContinuedProcessing },
                        set: { manager.setCustomLiveActivityDuringContinuedProcessing($0) }
                    )) {
                        Text(L("持续处理时同时显示自定义实时活动"))
                    }
                    .disabled(!appState.customLiveActivityEnabled)
                }

                if appState.keepAliveMode == .pictureInPicture {
                    Toggle(isOn: Binding(
                        get: { appState.auxiliaryPictureInPictureEnabled },
                        set: { manager.setAuxiliaryPictureInPictureEnabled($0) }
                    )) {
                        Text(L("辅助画中画"))
                    }
                    Text(L("辅助实时活动显示在灵动岛上。每次冷启动后，仅首次符合条件的任务开始时使用一次 160 × 1 视频；跟随任务时先启动辅助画中画，再启动保活画中画；常驻时辅助画中画启动成功后立即关闭。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                // 只有画中画才有悬浮窗，其它保活方式下这个滑块没有意义。
                if appState.keepAliveMode == .pictureInPicture {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(L("画中画窗口大小"))
                            Spacer()
                            Text(pipWindowSizeTitle)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }

                        Slider(
                            value: Binding(
                                get: { appState.pipWindowHeight },
                                set: { manager.setPiPWindowHeight($0) }
                            ),
                            in: AppState.pipWindowHeightRange,
                            step: 1
                        )
                    }
                }

                if appState.keepAliveMode == .pictureInPicture {
                    VStack(alignment: .leading, spacing: 9) {
                        HStack {
                            Text(L("灵动岛刷新辅助 PiP 视频尺寸"))
                            Spacer()
                            Text("\(Int(islandRefreshVideoWidth)) × \(islandRefreshVideoHeight, specifier: "%.1f")")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }

                        HStack(spacing: 8) {
                            Text(L("宽"))
                                .foregroundStyle(.secondary)
                            Slider(value: $islandRefreshVideoWidth, in: 160...1280, step: 16)
                        }

                        HStack(spacing: 8) {
                            Text(L("高"))
                                .foregroundStyle(.secondary)
                            Slider(value: $islandRefreshVideoHeight, in: 0.1...720, step: 0.1)
                        }

                        HStack {
                            Text(L("启动后自动关闭"))
                            Spacer()
                            Text("\(islandRefreshPiPAutoCloseDelay, specifier: "%.1f") s")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $islandRefreshPiPAutoCloseDelay, in: 0...30, step: 0.1)
                        Text(L("从辅助 PiP 启动成功时开始计时，0 秒表示成功后立即关闭。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        IslandRefreshPiPPreview(
                            videoWidth: Int(islandRefreshVideoWidth),
                            videoHeight: islandRefreshVideoHeight,
                            autoCloseDelay: islandRefreshPiPAutoCloseDelay,
                            status: $islandRefreshPiPStatus
                        )
                        .frame(height: 150)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                        if !islandRefreshPiPStatus.isEmpty {
                            Text(islandRefreshPiPStatus)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(appState.keepAliveMode.detail)
                    if appState.keepAliveMode == .pictureInPicture {
                        Text(L("拖动到最左即最小：窗口高 0.1pt，视觉隐藏、不影响操作；越往右窗口越大。"))
                        Text(L("使用画中画保活时，实时活动可能不会显示在灵动岛上。遇到这种情况，可用下面的计算视频辅助 PiP 测试触发系统刷新。"))
                        Text(L("辅助 PiP 不是保活窗口；视频由画布实时生成，宽高用于调整视频画幅比例，高度最低为 0.1。请直接点预览内的「启动辅助 PiP」测试。"))
                    }
                }
            }

            // 系统下载和仅前台下载都没有额外保活，持续处理则由系统
            // 按当前下载任务授予执行时间，这三档都不需要选生命周期。
            if appState.keepAliveMode.startsKeepAlive,
               appState.keepAliveMode != .continuedProcessing {
                Section {
                    SettingsPickerRow(
                        title: L("保活模式"),
                        selection: Binding(
                            get: { appState.keepAliveLifetime },
                            set: { manager.setKeepAliveLifetime($0) }
                        ),
                        options: KeepAliveLifetime.allCases.map {
                            SettingsPickerOption(value: $0, title: $0.title)
                        }
                    )
                } footer: {
                    Text(L("跟随任务：有下载任务时才保活。常驻：进入前台即拉起并一直保持，直到切换到「系统下载」或「仅前台下载」。"))
                }
            }

            if appState.keepAliveMode.startsKeepAlive,
               appState.keepAliveMode != .silentAudio {
                Section {
                    Toggle(isOn: Binding(
                        get: { appState.keepAliveSilentAudioFallback },
                        set: { manager.setKeepAliveSilentAudioFallback($0) }
                    )) {
                        Text(L("中断后改用静音音频"))
                    }
                } footer: {
                    Text(L("开启后，画中画或持续处理被系统中断时会自动改用静音音频继续下载。这会占用音频会话，可能打断其他 App 正在播放的声音。"))
                }
            }

            // 只有画中画需要共存保护；选了其它保活方式时这一组整段隐藏。
            if appState.keepAliveMode == .pictureInPicture {
                Section {
                    SettingsPickerRow(
                        title: L("共存保护不可用时"),
                        selection: Binding(
                            get: { appState.pipCoexistenceFallback },
                            set: { manager.setPiPCoexistenceFallback($0) }
                        ),
                        options: PiPCoexistenceFallback.allCases.map {
                            SettingsPickerOption(value: $0, title: $0.title)
                        }
                    )
                } footer: {
                    Text(L("画中画可能与其他 App 的画中画互相打断。这里选择共存保护不可用时如何处理。"))
                }
            }


        }
        .navigationTitle(L("后台下载"))
        .navigationBarTitleDisplayMode(.inline)
    }

    /// 滑块当前值说明：最左为「最小」（隐藏），其余显示高度点数。
    var pipWindowSizeTitle: String {
        appState.pipWindowHeight < 1 ? L("最小") : "\(Int(appState.pipWindowHeight.rounded())) pt"
    }
}

/// 「解析规则」开关的二级页（各视频站点 + Sniffer）。
///
/// 站点数量增长后，这里会自动变长，不用改设置主页的结构。
