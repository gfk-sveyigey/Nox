import Foundation
import NoxCore

/// Immutable locations keep delegate staging and publication in the same injected storage tree.
struct DownloadFileLocations: Sendable {
    let partsRoot: URL
    let stagingRoot: URL
    let commitsRoot: URL
    let documents: URL
    static var live: Self {
        .init(partsRoot: DownloadStorage.partsRoot, stagingRoot: DownloadStorage.stagingRoot,
              commitsRoot: DownloadCommitStore.live.root, documents: DownloadStorage.documentsDirectory)
    }
    var commits: DownloadCommitStore { .init(root: commitsRoot, documents: documents, stagingRoot: stagingRoot) }
    func partsDirectory(for id: UUID) -> URL { partsRoot.appendingPathComponent(id.uuidString, isDirectory: true) }
    func stagingDirectory(for id: UUID) -> URL { stagingRoot.appendingPathComponent(id.uuidString, isDirectory: true) }
}

extension DownloadManager {
    public var credentialGeneration: UUID { store.downloadCredentialGeneration }

    @discardableResult
    public func revokeCredentials() -> Bool {
        // Stop every old generation BEFORE persistence or WebKit cleanup can fail.
        let targets = store.downloads.filter { $0.status == .queued || $0.status == .downloading }
        for record in targets { performPause(record, errorMessage: DownloadRequestError.credentialsRevoked.localizedDescription) }
        let saved = store.revokeDownloadCredentials()
        credentialsPersistenceFailed = !saved
        reconcileTaskQueue(reason: "credentials revoked")
        return saved
    }

    func requestContext(for record: DownloadRecord) -> DownloadRequestContext {
        record.metadata?.requestContext ?? .legacy(sourcePageURL: record.metadata?.originalPageURL ?? record.refererURL,
            headers: record.metadata?.requestHeaders ?? [:], generation: credentialGeneration)
    }

    /// Background tasks from a previous process cannot be trusted without their live run lease.
    /// Explicitly cancel/reject them, then resume only validated, already committed disk parts.
    public func attachBackgroundSession() async {
        if let attachmentTask { await attachmentTask.value; return }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let tasks = await self.session.allTasks
            for task in tasks {
                let key = DownloadTaskKey(session: self.session, task: task)
                if self.callbackRegistry.lookup(key, description: task.taskDescription) == nil { task.cancel() }
            }
            await self.drainDownloadWork()
            self.isSessionAttached = true
            self.recoverPendingCommits()
            self.reconcileTaskQueue(reason: "background session attached")
        }
        attachmentTask = task
        await task.value
    }

    public func attachBackgroundSession(identifier: String) async {
        guard identifier == "com.aholic.nox.downloads" else {
            BackgroundSessionEvents.shared.complete(identifier: identifier)
            return
        }
        await attachBackgroundSession()
        // Completion is owned by the actual didFinishEvents callback, never by attachment alone.
    }

    public func performBackgroundRecoveryAndWait() async -> Bool {
        await attachBackgroundSession()
        guard !Task.isCancelled else { return false }
        refreshMissingFiles()
        reconcileTaskQueue(reason: "background recovery")
        await drainDownloadWork()
        return !Task.isCancelled
    }

    public func finishBackgroundEvents(identifier: String) async {
        guard identifier == "com.aholic.nox.downloads" else {
            BackgroundSessionEvents.shared.complete(identifier: identifier); return
        }
        await attachBackgroundSession()
        if !backgroundEventsFinished {
            await withCheckedContinuation { eventWaiters.append($0) }
        }
        await drainDownloadWork()
        guard !Task.isCancelled else { return }
        _ = store.persistDownloadsReliably()
        BackgroundSessionEvents.shared.complete(identifier: identifier)
    }

    func drainDownloadWork() async {
        // Delegate callbacks register work synchronously, before scheduling their MainActor continuation.
        // Queued HLS results retain delivery until merge is registered; publication takes over from merge.
        // This ownership chain makes zero a barrier without guessing how often a successor has run.
        while !Task.isCancelled {
            let pending = callbackRegistry.pendingWork
            downloadWorkDidPoll?(pending)
            if pending == 0 { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func recoverPendingCommits() {
        for var record in store.downloads {
            if DownloadCommitStore.live.isDeleted(record.id) {
                if deleteLocalArtifacts(for: record) { store.removeDownload(record) }
                continue
            }
            guard DownloadCommitStore.live.hasPending(record.id) else { continue }
            do {
                if let entry = try DownloadCommitStore.live.recover(recordID: record.id) {
                    bind(&record, to: entry)
                    store.updateDownload(record, persist: false)
                    if store.persistDownloadsReliably() {
                        try DownloadCommitStore.live.acknowledge(record.id)
                        try? FileManager.default.removeItem(at: DownloadStorage.partsDirectory(for: record.id))
                        try? FileManager.default.removeItem(at: DownloadStorage.stagingDirectory(for: record.id))
                    }
                }
            } catch {
                record.status = .failed
                record.errorMessage = L("Download commit recovery failed; original evidence retained.")
                store.updateDownload(record)
            }
        }
    }

    private func bind(_ record: inout DownloadRecord, to entry: DownloadCommitStore.Entry) {
        record.fileName = entry.filename
        record.fileURL = fileLocations.documents.appendingPathComponent(entry.filename)
        record.status = .finished; record.progress = 1; record.errorMessage = nil
        record.receivedBytes = entry.bytes; record.totalBytes = entry.bytes
    }

    func publishCompletion(recordID: UUID, token: UUID, source: URL, proposed: String) throws {
        guard isCurrentRun(recordID, token: token), let gate = runGuards[recordID],
              var record = store.downloads.first(where: { $0.id == recordID }), record.status == .downloading else {
            throw CancellationError()
        }
        let entry = try gate.access {
            try fileLocations.commits.publish(recordID: recordID, source: source, proposedFilename: Self.safeFilename(proposed))
        }
        guard isCurrentRun(recordID, token: token) else { return }
        bind(&record, to: entry)
        store.updateDownload(record, persist: false)
        if store.persistDownloadsReliably() {
            try? fileLocations.commits.acknowledge(recordID)
            try gate.access {
                try? FileManager.default.removeItem(at: fileLocations.partsDirectory(for: recordID))
                try? FileManager.default.removeItem(at: fileLocations.stagingDirectory(for: recordID))
            }
        }
        clearTransferStats(for: recordID)
        logCompletion(record)
    }
}
