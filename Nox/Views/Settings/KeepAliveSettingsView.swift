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
    @ObservedObject var liveActivity: DownloadLiveActivityManager
    @ObservedObject var videoPiPTest: VideoPiPTestController

    init(
        manager: DownloadManager,
        liveActivity: DownloadLiveActivityManager,
        videoPiPTest: VideoPiPTestController
    ) {
        _manager = ObservedObject(wrappedValue: manager)
        _liveActivity = ObservedObject(wrappedValue: liveActivity)
        _videoPiPTest = ObservedObject(wrappedValue: videoPiPTest)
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
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(appState.keepAliveMode.detail)
                    if appState.keepAliveMode == .pictureInPicture {
                        Text(L("拖动到最左即最小：窗口高 0.1pt，视觉隐藏、不影响操作；越往右窗口越大。"))
                    }
                }
            }

            Section {
                Button {
                    liveActivity.toggleTestActivity()
                } label: {
                    Label(
                        L(liveActivity.isTestingLiveActivity ? "停止实时活动测试" : "开始实时活动测试"),
                        systemImage: liveActivity.isTestingLiveActivity ? "stop.circle" : "dot.radiowaves.left.and.right"
                    )
                }

                Button {
                    liveActivity.triggerIslandAlertForTesting()
                } label: {
                    Label(L("触发灵动岛提示更新"), systemImage: "bell.badge")
                }
                .disabled(!liveActivity.isTestingLiveActivity)

                VideoPiPTestPreview(controller: videoPiPTest)
                    .frame(height: 120)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .accessibilityLabel(L("视频画中画测试预览"))

                Button {
                    if videoPiPTest.isPictureInPictureActive || videoPiPTest.isPictureInPictureStarting {
                        videoPiPTest.stop()
                    } else {
                        videoPiPTest.start()
                    }
                } label: {
                    Label(
                        L(videoPiPTest.isPictureInPictureStarting
                            ? "正在启动视频画中画…"
                            : videoPiPTest.isPictureInPictureActive
                                ? "停止视频画中画"
                                : "启动视频画中画"),
                        systemImage: videoPiPTest.isPictureInPictureActive || videoPiPTest.isPictureInPictureStarting
                            ? "pip.exit"
                            : "pip.enter"
                    )
                }

                if !videoPiPTest.statusMessage.isEmpty {
                    Text(videoPiPTest.statusMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text(L("诊断测试"))
            } footer: {
                Text(L("实时活动测试会创建并每秒更新一条独立测试活动；「触发灵动岛提示更新」会发送一次系统提示，可能播放提示音并展开实时活动。视频画中画使用本地循环视频和标准 AVPlayer PiP。测试结束后再次点击对应按钮停止。"))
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
