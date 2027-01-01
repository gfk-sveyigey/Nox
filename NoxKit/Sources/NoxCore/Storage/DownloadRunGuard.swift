import Foundation

/// Invalidation is a write barrier. Each disk mutation, including error cleanup, holds this gate.
/// Long copies release it between chunks; invalidation waits for the current mutation to finish.
public final class DownloadRunGuard: @unchecked Sendable {
    public let recordID: UUID
    public let token: UUID
    private let lock = NSRecursiveLock()
    private var valid = true
    public init(recordID: UUID, token: UUID) { self.recordID = recordID; self.token = token }
    public func invalidate() { lock.lock(); valid = false; lock.unlock() }
    public func check() throws { try access {} }
    @discardableResult
    public func access<T>(_ work: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        guard valid else { throw CancellationError() }
        return try work()
    }
}
