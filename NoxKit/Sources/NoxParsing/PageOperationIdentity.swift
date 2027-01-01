import Foundation
import NoxCore

/// A document/route/rule epoch, separate from a URL (A → B → A is three epochs).
@MainActor
public final class PageOperationIdentity {
    public private(set) var generation = UUID()
    public init() {}
    @discardableResult public func invalidate() -> UUID {
        generation = UUID()
        return generation
    }
    public func isCurrent(_ generation: UUID) -> Bool { self.generation == generation }
    public func check(_ generation: UUID) throws {
        try Task.checkCancellation()
        guard isCurrent(generation) else { throw CancellationError() }
    }
}

public enum BrowserOrigin {
    public static func value(_ url: URL) -> String? {
        DownloadRequestContext.origin(of: url)
    }

    public static func isSame(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let origin = value(lhs) else { return false }
        return origin == value(rhs)
    }
}
