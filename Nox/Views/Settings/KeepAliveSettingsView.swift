import SwiftUI
import NoxCore
import NoxKeepAlive
import NoxParsing
import NoxDownload
import NoxState

struct KeepAliveSettingsView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var localization = LocalizationManager.shared
    @ObservedObject var manager: DownloadManager
    @State private var executionState: KeepAliveExecutionState

    init(manager: DownloadManager) {
        _manager = ObservedObject(wrappedValue: manager)
        _executionState = State(initialValue: manager.keepAliveExecutionState)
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
                    Text(L("画中画窗口与系统控件由 iOS 管理，内容为可见的下载进度。"))
                        .foregroundStyle(.secondary)
                }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(modeDetail)
                }
            }

            if appState.keepAliveMode == .pictureInPicture {
                Section {
                    Toggle(isOn: Binding(
                        get: { appState.auxiliaryPictureInPictureEnabled },
                        set: { manager.setAuxiliaryPictureInPictureEnabled($0) }
                    )) {
                        Text(L("辅助画中画"))
                    }
                } footer: {
                    Text(L("每次冷启动首次符合条件时尝试公开 WebKit 辅助画中画，再继续主画中画。失败会继续主流程；系统是否展示画中画或实时活动由 iOS 决定。"))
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
                    Text(L("跟随任务：有任务时尝试启动。常驻：进入前台后即尝试启动；系统仍可能拒绝或中断，不能保证持续运行。"))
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

            // 画中画只提供公开尝试、音频或停止三种选择。
            if appState.keepAliveMode == .pictureInPicture {
                Section {
                    SettingsPickerRow(
                        title: L("无法保证与其他画中画共存时"),
                        selection: Binding(
                            get: { appState.pipCoexistenceFallback },
                            set: { manager.setPiPCoexistenceFallback($0) }
                        ),
                        options: PiPCoexistenceFallback.allCases.map {
                            SettingsPickerOption(value: $0, title: coexistenceTitle($0))
                        }
                    )
                } footer: {
                    Text(L("公开接口无法保护或检测其他 App 的画中画。选择继续尝试时，系统可能切换已有画中画；也可改用静音音频或停止额外后台方式。"))
                }
            }

            Section {
                LabeledContent(L("实际后台状态"), value: executionTitle)
            } footer: {
                Text(L("偏好、请求受理与实际开始是不同状态。开始或显示回调只证明当时状态，下载字节与系统行为仍需独立观察。"))
            }
        }
        .onReceive(manager.keepAliveExecutionStatePublisher) { executionState = $0 }
        .navigationTitle(L("后台下载"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private var executionTitle: String {
        switch executionState.phase {
        case .idle: return appState.keepAliveMode.startsKeepAlive ? L("尚未启动") : L("无额外后台策略")
        case .starting: return L("正在请求启动")
        case .submitted: return L("请求已受理，等待系统开始")
        case .running: return L("已观察到开始")
        case .interrupted: return L("已中断或启动失败")
        }
    }

    private var modeDetail: String {
        switch appState.keepAliveMode {
        case .pictureInPicture: return L("通过公开 AVKit 接口展示下载进度。需要前台窗口与系统支持，可能被拒绝或中断；不隐藏系统控件，也不保证与其他 App 的画中画共存。")
        case .continuedProcessing: return L("在前台提交持续处理请求后等待系统开始，受理不等于运行；系统可以延迟、取消或结束任务。")
        case .silentAudio: return L("循环播放极低电平音频，可能占用音频会话并影响其他 App 的声音；系统仍可能中断。")
        case .off: return L("使用系统后台下载会话传输；分片编排、恢复和合并仍受系统执行机会影响。")
        case .foregroundOnly: return L("进入后台暂停，返回前台继续；系统回收后的恢复与正常前后台切换分别处理。")
        }
    }

    private func coexistenceTitle(_ value: PiPCoexistenceFallback) -> String {
        switch value {
        case .keepAlive: return L("尝试公开画中画")
        case .silentAudio: return L("改用静音音频")
        case .stop: return L("停止额外后台方式")
        }
    }

}

/// 「解析规则」开关的二级页（各视频站点 + Sniffer）。
///
/// 站点数量增长后，这里会自动变长，不用改设置主页的结构。
