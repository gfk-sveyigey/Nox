import Foundation
import NoxCore

extension DownloadManager {
    func beginHLS(_ record: DownloadRecord, token: UUID) async {
        let id = record.id
        guard isCurrentRun(id, token: token), let gate = runGuards[id] else { return }
        let desired = store.m3u8SegmentConcurrency > 0 ? store.m3u8SegmentConcurrency :
            (store.experimentalMultiThreadDownload ? store.multiThreadSegmentCount : NoxDefaults.defaultHLSConcurrency)
        let concurrency = min(max(desired, 1), NoxDefaults.maxHLSConcurrency)
        var updated = record
        updated.status = .downloading; updated.errorMessage = nil; updated.threadCount = concurrency
        updated.progress = 0; updated.receivedBytes = 0; updated.totalBytes = nil; updated.segmentCount = nil
        updated.resourceIdentity = nil
        store.updateDownload(updated)
        transfers[id] = TransferStats(); speedMeters[id] = nil; hlsProgress[id] = nil
        if systemServicesEnabled { startProgressTimerIfNeeded() }
        let snapshot = requestContext(for: record)
        let ticket = DownloadWorkTicket(registry: callbackRegistry)
        defer { ticket.end() }
        let segmentLoader: HLSDownloader.SegmentLoader?
        if store.keepAliveMode.usesBackgroundHLSSegments && !snapshot.requiresRedirectFiltering {
            segmentLoader = { [weak self] request, recordID, index, _ in
                guard let self else { throw CancellationError() }
                return try await self.fetchHLSSegment(request, recordID: recordID, segmentIndex: index,
                                                       token: token, context: snapshot, onFailureReady: { ticket.begin() })
            }
        } else { segmentLoader = nil }
        let downloader = makeHLSDownloader?(concurrency, allowsCellularDownloads, segmentLoader) ??
            HLSDownloader(concurrency: concurrency, allowsCellularAccess: allowsCellularDownloads, segmentLoader: segmentLoader,
                          partsRoot: fileLocations.partsRoot, stagingRoot: fileLocations.stagingRoot)
        do {
            let output = try await downloader.download(recordID: id, playlistURL: record.sourceURL, context: snapshot,
                    runGuard: gate, ioActivity: { [registry = callbackRegistry] active in
                        if active { registry.beginWork() } else { registry.endWork() }
                    }, onFailureReady: { ticket.begin() }, onOutputReady: { ticket.begin() }) { [weak self] progress in
                guard let self else { return }
                self.callbackRegistry.beginWork()
                Task { @MainActor in
                    defer { self.callbackRegistry.endWork() }
                    guard self.isCurrentRun(id, token: token) else { return }
                    self.hlsProgress[id] = progress
                    if var live = self.store.downloads.first(where: { $0.id == id }), live.segmentCount != progress.total {
                        live.segmentCount = progress.total; self.store.updateDownload(live)
                    }
                    self.publishProgressIfNeeded()
                }
            }
            guard isCurrentRun(id, token: token) else { return }
            finishHLS(recordID: id, token: token, output: output)
        } catch {
            // The downloader has unwound, but its terminal ticket still owns this MainActor work.
            await downloader.handoffHooks.beforeFailureHandling?(ticket)
            guard isCurrentRun(id, token: token) else { return }
            abort(id: id, token: token, message: downloadErrorMessage(for: error))
        }
    }

    func fetchHLSSegment(_ request: URLRequest, recordID: UUID, segmentIndex: Int, token: UUID,
                         context: DownloadRequestContext, onFailureReady: @escaping @Sendable () -> Void) async throws -> HLSLoadedSegment {
        guard isCurrentRun(recordID, token: token), let gate = runGuards[recordID],
              context.credentialGeneration == credentialGeneration else { throw CancellationError() }
        let selectedSession = context.requiresRedirectFiltering ? foregroundSession : session
        let task = selectedSession.downloadTask(with: request)
        let identity = DownloadTaskIdentity(recordID: recordID, runToken: token, segmentIndex: segmentIndex, kind: "hls", nonce: UUID())
        task.taskDescription = identity.description
        let key = DownloadTaskKey(session: selectedSession, task: task)
        let handoff = DownloadWorkTicket(registry: callbackRegistry)
        defer { handoff.end() }
        do {
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await withCheckedThrowingContinuation { continuation in
                    hlsSegmentContexts[key] = HLSSegmentContext(recordID: recordID, task: task, continuation: continuation,
                        identity: identity, requestContext: context)
                    callbackRegistry.register(.init(identity: identity, gate: gate, handoff: handoff), key: key)
                    task.resume()
                }
            } onCancel: { task.cancel() }
        } catch {
            // Delegate removal started handoff before resuming this failed continuation.
            onFailureReady()
            throw error
        }
    }

    func finishHLS(recordID: UUID, token: UUID, output: HLSOutput) {
        guard isCurrentRun(recordID, token: token), let record = store.downloads.first(where: { $0.id == recordID }) else { return }
        defer {
            if isCurrentRun(recordID, token: token) { resetScheduling(for: recordID); releaseSlot(recordID, token: token) }
        }
        let fallback = "\(record.title)-\(record.quality).mp4"
        let stem = (Self.safeFilename(record.desiredFilename ?? fallback) as NSString).deletingPathExtension
        do {
            try publishCompletion(recordID: recordID, token: token, source: output.url, proposed: "\(stem).\(output.fileExtension)")
        } catch {
            guard isCurrentRun(recordID, token: token) else { return }
            abort(id: recordID, token: token, message: error.localizedDescription)
        }
    }
}
