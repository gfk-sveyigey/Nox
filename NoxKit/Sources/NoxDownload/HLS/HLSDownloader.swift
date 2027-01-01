import Foundation
import NoxCore

final class HLSDownloader {
    typealias SegmentLoader = @Sendable (URLRequest, UUID, Int, String) async throws -> HLSLoadedSegment
    // Empty in production; tests can observe queued results and park terminal handling after unwind.
    struct HandoffHooks: Sendable {
        var beforeConsumingParts: (@Sendable () async throws -> Void)?
        var partReady: (@Sendable (Int) -> Void)?
        var beforeFailureHandling: (@Sendable (DownloadWorkTicket) async -> Void)?
    }
    private final class PartResult: @unchecked Sendable {
        let bytes: Int64
        private let delivery: DownloadWorkTicket?
        private let onDiscard: @Sendable () -> Void
        private let lock = NSLock()
        private var released = false
        init(bytes: Int64, delivery: DownloadWorkTicket?, onDiscard: @escaping @Sendable () -> Void) {
            self.bytes = bytes; self.delivery = delivery; self.onDiscard = onDiscard
        }
        func end() { release(discarded: false) }
        private func release(discarded: Bool) {
            lock.lock()
            guard !released else { lock.unlock(); return }
            released = true
            lock.unlock()
            if discarded { onDiscard() }
            delivery?.end()
        }
        // A throwing/cancelled group can discard results without ever delivering them to its parent.
        deinit { release(discarded: true) }
    }
    struct Progress: Sendable {
        let completed: Int
        let total: Int
        let bytes: Int64
        let estimatedTotalBytes: Int64
    }
    let concurrency: Int
    let allowsCellularAccess: Bool
    let segmentLoader: SegmentLoader?
    let partsRoot: URL
    let stagingRoot: URL
    let configuration: @Sendable () -> URLSessionConfiguration
    let handoffHooks: HandoffHooks
    init(concurrency: Int = 4, allowsCellularAccess: Bool = true, segmentLoader: SegmentLoader? = nil,
         partsRoot: URL = DownloadStorage.partsRoot, stagingRoot: URL = DownloadStorage.stagingRoot,
         configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral },
         handoffHooks: HandoffHooks = .init()) {
        self.concurrency = max(1, concurrency); self.allowsCellularAccess = allowsCellularAccess; self.segmentLoader = segmentLoader
        self.partsRoot = partsRoot; self.stagingRoot = stagingRoot; self.configuration = configuration
        self.handoffHooks = handoffHooks
    }

    func download(recordID: UUID, playlistURL: URL, context: DownloadRequestContext, runGuard gate: DownloadRunGuard,
                  ioActivity: @escaping @Sendable (Bool) -> Void = { _ in },
                  onFailureReady: @escaping @Sendable () -> Void = {},
                  onOutputReady: @escaping @Sendable () -> Void = {},
                  onProgress: (@Sendable (Progress) -> Void)? = nil) async throws -> HLSOutput {
        var outputReady = false
        defer { if !outputReady { onFailureReady() } }
        let client = DownloadHTTPClient(context: context, runGuard: gate, allowsCellularAccess: allowsCellularAccess, configuration: configuration)
        let parts = partsRoot.appendingPathComponent(recordID.uuidString, isDirectory: true)
        let staging = stagingRoot.appendingPathComponent(recordID.uuidString, isDirectory: true)
        // A manifest fingerprint is not a validator for segment representations. Without immutable
        // per-resource validators do not reuse parts/checkpoints across runs or process lifetimes.
        ioActivity(true)
        do {
            var initialized = false
            defer {
                if !initialized { onFailureReady() }
                ioActivity(false)
            }
            try gate.access {
                try DownloadStorage.removeIfPresent(parts)
                try DownloadStorage.removeIfPresent(staging)
                try FileManager.default.createDirectory(at: parts, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            }
            initialized = true
        }
        func load(_ url: URL) async throws -> HLSPlaylist {
            let (data, response) = try await client.fetch(url, limit: 4 * 1024 * 1024)
            guard response.statusCode == 200, let finalURL = response.url,
                  let text = String(data: data, encoding: .utf8) else { throw ParserError.invalidManifest }
            return try HLSPlaylist.parse(text, baseURL: finalURL)
        }
        var playlist = try await load(playlistURL)
        var depth = 0
        while playlist.isMaster, depth < 3 {
            guard let variant = playlist.variants.max(by: { $0.bandwidth < $1.bandwidth }) else { throw ParserError.invalidManifest }
            playlist = try await load(variant.url); depth += 1
        }
        guard !playlist.isMaster else { throw ParserError.invalidManifest }
        let media = playlist
        var key: Data?
        if let keyURL = media.keyURL {
            key = try await client.fetch(keyURL, limit: 16).0
            guard key?.count == 16 else { throw HLSCrypto.Failure.badKeyLength(key?.count ?? 0) }
        }
        let contentKey = key
        let initialization = parts.appendingPathComponent("init.part")
        let loader = segmentLoader
        let allowCellular = allowsCellularAccess
        let token = gate.token.uuidString
        func fetchPart(url: URL, index: Int, sequence: Int, destination: URL, isInit: Bool) async throws -> PartResult {
            var lastError: Error = DownloadRequestError.invalidResponse
            for attempt in 0..<3 {
                try Task.checkCancellation(); try gate.check()
                var delivery: DownloadWorkTicket?
                defer {
                    if let delivery { onFailureReady(); delivery.end() }
                }
                do {
                    let data: Data
                    if let loader {
                        var request = try context.applying(to: url, generation: context.credentialGeneration)
                        request.allowsCellularAccess = allowCellular
                        let delivered = try await loader(request, recordID, index, token)
                        delivery = delivered.ticket
                        data = delivered.data
                    } else {
                        let result = try await client.fetch(url, limit: 64 * 1024 * 1024)
                        guard result.1.statusCode == 200 else { throw DownloadRequestError.invalidResponse }
                        data = result.0
                    }
                    var partReady = false
                    ioActivity(true)
                    defer {
                        if !partReady { onFailureReady() }
                        ioActivity(false)
                    }
                    let payload: Data
                    if let key = contentKey, !isInit {
                        payload = try HLSCrypto.decrypt(data, key: key, iv: media.keyIV ?? HLSCrypto.defaultIV(sequence: sequence))
                    } else { payload = data }
                    try HLSMediaValidation.validate(payload, initialization: isInit, fragmented: media.initSegmentURL != nil)
                    try Task.checkCancellation()
                    try gate.access {
                        let temporary = destination.appendingPathExtension("tmp")
                        try payload.write(to: temporary, options: .atomic)
                        // The run guard serializes replacement and invalidation, not a check after writing.
                        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
                        try FileManager.default.moveItem(at: temporary, to: destination)
                    }
                    // The queued child result owns delivery even after this function's I/O ends.
                    let result = PartResult(bytes: Int64(payload.count), delivery: delivery, onDiscard: onFailureReady)
                    delivery = nil
                    partReady = true
                    return result
                } catch {
                    onFailureReady()
                    try gate.check(); try Task.checkCancellation()
                    lastError = error
                    if attempt < 2 { try await Task.sleep(for: .milliseconds(250 * (attempt + 1))) }
                }
            }
            throw lastError
        }
        if let url = media.initSegmentURL {
            let part = try await fetchPart(url: url, index: -1, sequence: 0, destination: initialization, isInit: true)
            part.end()
        }
        let total = media.segments.count
        var received: Int64 = 0
        var mergeDelivery: PartResult?
        defer {
            if let mergeDelivery { onFailureReady(); mergeDelivery.end() }
        }
        onProgress?(Progress(completed: 0, total: total, bytes: 0, estimatedTotalBytes: 0))
        let hooks = handoffHooks
        try await withThrowingTaskGroup(of: PartResult.self) { group in
            do {
                var cursor = 0
                func addNext() {
                    guard cursor < total else { return }
                    let index = cursor; cursor += 1
                    let segment = media.segments[index]
                    let destination = DownloadStorage.partURL(in: parts, index: index)
                    group.addTask {
                        let part = try await fetchPart(url: segment.url, index: index, sequence: segment.sequence, destination: destination, isInit: false)
                        hooks.partReady?(index)
                        return part
                    }
                }
                for _ in 0..<min(concurrency, total) { addNext() }
                try await hooks.beforeConsumingParts?()
                var completed = 0
                while let part = try await group.next() {
                    received += part.bytes; completed += 1
                    if completed == total { mergeDelivery = part } else { part.end() }
                    let estimate = received / Int64(completed) * Int64(total)
                    onProgress?(Progress(completed: completed, total: total, bytes: received, estimatedTotalBytes: estimate))
                    addNext()
                }
            } catch {
                // Take terminal ownership before the group cancels children and discards results.
                onFailureReady()
                throw error
            }
        }
        try gate.check(); try Task.checkCancellation()
        let ordered = (media.initSegmentURL == nil ? [] : [initialization]) + (0..<total).map { DownloadStorage.partURL(in: parts, index: $0) }
        let merged = staging.appendingPathComponent("merged.mp4")
        ioActivity(true)
        defer {
            if !outputReady { onFailureReady() }
            ioActivity(false)
        }
        // Register merge before ending the final result's delivery ownership.
        mergeDelivery?.end(); mergeDelivery = nil
        try await DownloadStorage.MergeGate.shared.acquire("merge-\(recordID)")
        defer { DownloadStorage.MergeGate.shared.release("merge-\(recordID)") }
        try gate.check()
        try await Task.detached(priority: .utility) {
            try DownloadStorage.concatenate(ordered, into: merged, resumableIdentity: token, runGuard: gate)
        }.value
        try gate.check(); try Task.checkCancellation()
        let output = try await HLSOutput.prepare(merged)
        // Hand the merge activity to record publication before releasing the current I/O ticket.
        onOutputReady()
        outputReady = true
        return output
    }
}
