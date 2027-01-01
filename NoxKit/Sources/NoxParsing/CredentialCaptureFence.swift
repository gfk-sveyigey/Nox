import Combine
import Foundation

/// Serializes credential capture against asynchronous website-data deletion.
/// All browser instances share this fence; a token is invalid forever after beginClearing.
@MainActor
public final class CredentialCaptureFence {
    public static let shared = CredentialCaptureFence()
    public let invalidations = PassthroughSubject<Void, Never>()
    private var revision = UUID()
    private var clearances = Set<UUID>()
    public init() {}
    public var isClearing: Bool { !clearances.isEmpty }
    public func captureToken() -> UUID? { isClearing ? nil : revision }
    public func isValid(_ token: UUID) -> Bool { !isClearing && token == revision }
    @discardableResult public func beginClearing() -> UUID {
        revision = UUID()
        let operation = UUID()
        clearances.insert(operation)
        invalidations.send(())
        return operation
    }
    public func endClearing(_ operation: UUID) { clearances.remove(operation) }
}
