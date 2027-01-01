import NoxCore
import NoxKeepAlive

enum DownloadExecutionPolicy {
    static func shouldWait(configured: KeepAliveMode, execution: KeepAliveExecutionState, isBackground: Bool) -> Bool {
        isBackground && configured.startsKeepAlive && execution.phase != .running
    }
    static func isInterruption(configured: KeepAliveMode, execution: KeepAliveExecutionState, isBackground: Bool) -> Bool {
        isBackground && configured.startsKeepAlive && (execution.phase == .idle || execution.phase == .interrupted)
    }
}
