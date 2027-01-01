import NoxCore

/// Strategy intent and system execution are separate. `running` is published
/// only after the strategy's observable start; it cannot promise future uptime.
public struct KeepAliveExecutionState: Equatable {
    public enum Phase: String, Equatable {
        case idle, starting, submitted, running, interrupted
    }

    public let phase: Phase
    public let mode: KeepAliveMode

    public init(phase: Phase, mode: KeepAliveMode) {
        self.phase = phase
        self.mode = mode
    }

    public var isPending: Bool { phase == .starting || phase == .submitted }
}
