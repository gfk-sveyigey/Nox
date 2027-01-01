import Foundation
import NoxCore
import NoxKeepAlive

extension DownloadManager {
    func assemble(recordID: UUID, token: UUID, segments: [DownloadSegment], partsDirectory: URL) async {
        guard isCurrentRun(recordID, token: token), let gate = runGuards[recordID],
              assemblingTokens.insert(token).inserted,
              let record = store.downloads.first(where: { $0.id == recordID }) else { return }
        defer {
            assemblingTokens.remove(token)
            if isCurrentRun(recordID, token: token) { resetScheduling(for: recordID); releaseSlot(recordID, token: token) }
        }
        let staging = DownloadStorage.stagingDirectory(for: recordID)
        let temporary = staging.appendingPathComponent("merged.tmp")
        do {
            try gate.access { try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true) }
            let parts = segments.sorted { $0.index < $1.index }.map { DownloadStorage.partURL(in: partsDirectory, index: $0.index) }
            let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
            let identity = (try record.resourceIdentity.map { try encoder.encode($0).base64EncodedString() }) ?? token.uuidString
            try await DownloadStorage.MergeGate.shared.acquire("merge-\(recordID)")
            defer { DownloadStorage.MergeGate.shared.release("merge-\(recordID)") }
            guard isCurrentRun(recordID, token: token) else { return }
            try await Task.detached(priority: .utility) {
                try DownloadStorage.concatenate(parts, into: temporary, resumableIdentity: identity, runGuard: gate)
            }.value
            guard isCurrentRun(recordID, token: token) else { return }
            let size = DownloadStorage.fileSize(at: temporary)
            guard size > 0, record.totalBytes == nil || record.totalBytes == size else { throw DownloadRequestError.invalidResponse }
            try DownloadFileValidation.validate(temporary, record: record)
            let fallback = "\(record.title)-\(record.quality).\(Self.fileExtension(for: record.format))"
            try publishCompletion(recordID: recordID, token: token, source: temporary, proposed: record.desiredFilename ?? fallback)
        } catch {
            // In particular, an old concatenate THROW must not clean or fail a new attempt.
            guard isCurrentRun(recordID, token: token) else { return }
            abort(id: recordID, token: token, message: error.localizedDescription)
        }
    }
}
