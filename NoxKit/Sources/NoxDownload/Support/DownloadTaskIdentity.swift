import Foundation
import NoxCore

struct DownloadTaskKey: Hashable, Sendable {
    let sessionID: ObjectIdentifier
    let taskIdentifier: Int
    init(session: URLSession, task: URLSessionTask) {
        sessionID = ObjectIdentifier(session); taskIdentifier = task.taskIdentifier
    }
}

struct DownloadTaskIdentity: Codable, Equatable, Sendable {
    let recordID: UUID
    let runToken: UUID
    let segmentIndex: Int
    let kind: String
    let nonce: UUID
    var description: String { "nox2:" + ((try? JSONEncoder().encode(self).base64EncodedString()) ?? "") }
    static func decode(_ value: String?) -> Self? {
        guard let value, value.hasPrefix("nox2:"), let data = Data(base64Encoded: String(value.dropFirst(5))) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

final class DownloadCallbackRegistry: @unchecked Sendable {
    struct Entry: Sendable {
        let identity: DownloadTaskIdentity
        let gate: DownloadRunGuard
        // Started when the delegate removes the registered continuation, before resuming it.
        let handoff: DownloadWorkTicket?
        init(identity: DownloadTaskIdentity, gate: DownloadRunGuard, handoff: DownloadWorkTicket? = nil) {
            self.identity = identity; self.gate = gate; self.handoff = handoff
        }
    }
    private let lock = NSLock()
    private var entries: [DownloadTaskKey: Entry] = [:]
    private var work = 0
    func register(_ entry: Entry, key: DownloadTaskKey) { lock.lock(); entries[key] = entry; lock.unlock() }
    func lookup(_ key: DownloadTaskKey, description: String?) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        guard let value = entries[key], value.identity == DownloadTaskIdentity.decode(description) else { return nil }
        return value
    }
    func remove(_ key: DownloadTaskKey) {
        lock.lock(); let entry = entries.removeValue(forKey: key); lock.unlock()
        entry?.handoff?.begin()
    }
    func invalidate(_ id: UUID) {
        lock.lock()
        let keys = entries.keys.filter { entries[$0]?.identity.recordID == id }
        let handoffs = keys.compactMap { entries.removeValue(forKey: $0)?.handoff }
        lock.unlock()
        handoffs.forEach { $0.begin() }
    }
    func beginWork() { lock.lock(); work += 1; lock.unlock() }
    func endWork() { lock.lock(); work -= 1; lock.unlock() }
    var pendingWork: Int { lock.lock(); defer { lock.unlock() }; return work }
}

/// Owns a single delivery or terminal handoff; ended tickets cannot be restarted by late callbacks.
final class DownloadWorkTicket: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    private var ended = false
    private let registry: DownloadCallbackRegistry
    init(registry: DownloadCallbackRegistry) { self.registry = registry }
    deinit { end() }
    var isActive: Bool { lock.lock(); defer { lock.unlock() }; return started }
    func begin() { lock.lock(); defer { lock.unlock() }; if !started && !ended { started = true; registry.beginWork() } }
    func end() { lock.lock(); defer { lock.unlock() }; ended = true; if started { started = false; registry.endWork() } }
}

struct HLSLoadedSegment: Sendable {
    let data: Data
    let ticket: DownloadWorkTicket
}
