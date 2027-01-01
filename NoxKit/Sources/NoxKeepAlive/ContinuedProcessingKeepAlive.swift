import BackgroundTasks
import Foundation
import UIKit
import NoxCore

/// iOS 26 的持续后台处理。
///
/// 用户在前台发起工作时提交；受理后仍须等待系统 handler 才算开始。
/// 系统可延迟、拒绝或终止任务；真实运行期间上报进度与响应取消。
@MainActor
public enum ContinuedProcessingBridge {
    /// Namespace only. Info.plist permits this prefix followed by ".*";
    /// registration/submission use an exact, unique identifier per job.
    public static let identifier = "com.aholic.nox.continued-processing"

    public static var isSupported: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    public static func registerIfNeeded() {
        if #available(iOS 26.0, *) {
            ContinuedProcessingKeepAlive.shared.registerIfNeeded()
        }
    }

    static var isLive: Bool {
        if #available(iOS 26.0, *) {
            return ContinuedProcessingKeepAlive.shared.isLive
        }
        return false
    }

    static var isRunning: Bool {
        if #available(iOS 26.0, *) { return ContinuedProcessingKeepAlive.shared.isRunning }
        return false
    }

    static var onStarted: (() -> Void)? {
        get {
            if #available(iOS 26.0, *) { return ContinuedProcessingKeepAlive.shared.onStarted }
            return nil
        }
        set {
            if #available(iOS 26.0, *) { ContinuedProcessingKeepAlive.shared.onStarted = newValue }
        }
    }

    static var onInterruption: (() -> Void)? {
        get {
            if #available(iOS 26.0, *) {
                return ContinuedProcessingKeepAlive.shared.onInterruption
            }
            return nil
        }
        set {
            if #available(iOS 26.0, *) {
                ContinuedProcessingKeepAlive.shared.onInterruption = newValue
            }
        }
    }

    static func start() throws {
        guard #available(iOS 26.0, *) else {
            throw KeepAliveError.unsupported(L("持续处理"))
        }
        try ContinuedProcessingKeepAlive.shared.start()
    }

    static func stop() {
        if #available(iOS 26.0, *) {
            ContinuedProcessingKeepAlive.shared.stop()
        }
    }

    static func updateProgress(_ fraction: Double) {
        if #available(iOS 26.0, *) {
            ContinuedProcessingKeepAlive.shared.updateProgress(fraction)
        }
    }
}

@available(iOS 26.0, *)
@MainActor
private final class ContinuedProcessingKeepAlive {
    static let shared = ContinuedProcessingKeepAlive()

    var onInterruption: (() -> Void)?
    var onStarted: (() -> Void)?

    private(set) var isLive = false
    var isRunning: Bool { task != nil && isLive }
    private var requestIdentifier: String?
    private var task: BGContinuedProcessingTask?
    private var heartbeat: Task<Void, Never>?
    private var startWatchdog: Task<Void, Never>?
    private var progressFraction: Double = 0
    /// 提交后等待系统真正开始的兜底时间。系统可能接受请求却暂时不调度。
    private static let startTimeout: Duration = .seconds(60)

    private init() {}

    func registerIfNeeded() {
        guard requestIdentifier == nil else { return }
        let identifier = ContinuedProcessingBridge.identifier + "." + UUID().uuidString
        let registered = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: identifier,
            using: nil
        ) { [weak self] backgroundTask in
            guard let self,
                  let task = backgroundTask as? BGContinuedProcessingTask else {
                backgroundTask.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                self.handle(task, identifier: identifier)
            }
        }
        if registered { requestIdentifier = identifier }
        else { LogStore.shared.warning("[keepalive.continued] registration rejected · \(identifier)") }
    }

    func start() throws {
        registerIfNeeded()
        guard isLive == false else { return }
        guard let identifier = requestIdentifier else {
            throw KeepAliveError.unavailable(L("持续处理"))
        }
        guard UIApplication.shared.applicationState == .active else {
            throw KeepAliveError.unavailable(L("持续处理"))
        }
        progressFraction = 0

        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier,
            title: L("正在下载"),
            subtitle: L("后台继续处理下载任务")
        )
        request.strategy = .queue

        do {
            try BGTaskScheduler.shared.submit(request)
            isLive = true
            LogStore.shared.info("[keepalive.continued] request submitted · app=active")
            startWatchdog?.cancel()
            startWatchdog = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.startTimeout)
                guard let self, !Task.isCancelled, self.isLive, self.task == nil,
                      self.requestIdentifier == identifier else { return }
                LogStore.shared.warning("[keepalive.continued] start timeout · task=not-started")
                self.isLive = false
                BGTaskScheduler.shared.cancel(
                    taskRequestWithIdentifier: identifier
                )
                self.requestIdentifier = nil
                self.onInterruption?()
            }
        } catch {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            requestIdentifier = nil
            throw KeepAliveError.unavailable(
                String(format: L("持续处理提交失败：%@"), error.localizedDescription)
            )
        }
    }

    func stop() {
        guard isLive || task != nil else { return }
        let identifier = requestIdentifier
        requestIdentifier = nil
        let wasRunning = task != nil
        isLive = false
        startWatchdog?.cancel()
        startWatchdog = nil
        heartbeat?.cancel()
        heartbeat = nil

        if let task {
            task.setTaskCompleted(success: true)
            self.task = nil
        } else if let identifier {
            BGTaskScheduler.shared.cancel(
                taskRequestWithIdentifier: identifier
            )
        }
        LogStore.shared.info("[keepalive.continued] stopped · task=\(wasRunning ? "running" : "not-started")")
    }

    func updateProgress(_ fraction: Double) {
        progressFraction = fraction.isFinite ? min(max(fraction, 0), 1) : 0
        guard let task else { return }
        task.progress.completedUnitCount = progressUnits
        task.updateTitle(
            task.title,
            subtitle: String(format: "%d%%", Int(progressFraction * 100))
        )
    }

    private var progressUnits: Int64 {
        Int64((progressFraction * 1000).rounded())
    }

    private func handle(_ task: BGContinuedProcessingTask, identifier: String) {
        if self.task === task { return }
        guard isLive, self.task == nil, requestIdentifier == identifier,
              task.identifier == identifier else {
            task.setTaskCompleted(success: false)
            return
        }

        self.task = task
        startWatchdog?.cancel()
        startWatchdog = nil
        task.progress.totalUnitCount = 1000
        task.progress.completedUnitCount = progressUnits
        task.expirationHandler = { [weak self, weak task] in
            Task { @MainActor in
                guard let self, let task, self.task === task else { return }
                self.expire()
            }
        }

        heartbeat?.cancel()
        heartbeat = Task { @MainActor [weak self, weak task] in
            while !Task.isCancelled {
                guard let self, let task, self.isLive, self.task === task else { return }
                task.progress.completedUnitCount = self.progressUnits
                try? await Task.sleep(for: .seconds(1))
            }
        }
        LogStore.shared.info("[keepalive.continued] started · task=running")
        onStarted?()
    }

    private func expire() {
        guard isLive else { return }
        isLive = false
        startWatchdog?.cancel()
        startWatchdog = nil
        heartbeat?.cancel()
        heartbeat = nil
        task?.setTaskCompleted(success: false)
        task = nil
        requestIdentifier = nil
        LogStore.shared.warning("[keepalive.continued] expired · task=interrupted")
        onInterruption?()
    }
}
