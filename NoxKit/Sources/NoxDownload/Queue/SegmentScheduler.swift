import Combine
import Foundation
import UIKit
import WebKit
import NoxCore
import NoxKeepAlive

// MARK: - 分片调度

extension DownloadManager {
    /// 登记分片计划并启动第一批下载。
    func schedule(
        record: DownloadRecord,
        token: UUID,
        segments: [DownloadSegment],
        totalBytes: Int64,
        concurrency: Int
    ) {
        let id = record.id
        guard isCurrentRun(id, token: token), let gate = runGuards[id] else { return }
        let partsDirectory = DownloadStorage.partsDirectory(for: id)

        var onDisk: Int64 = 0
        var pending: [Int] = []

        for segment in segments {
            let partURL = DownloadStorage.partURL(in: partsDirectory, index: segment.index)
            var actual = DownloadStorage.fileSize(at: partURL)
            if segment.length > 0, actual > segment.length {
                do { try gate.access { try DownloadStorage.removeIfPresent(partURL) }; actual = 0 }
                catch { abort(id: id, token: token, message: error.localizedDescription); return }
            }
            let existing = segment.length > 0 && actual <= segment.length ? actual : 0

            onDisk += existing

            if segment.length > 0, existing >= segment.length {
                completedSegments[id, default: []].insert(segment.index)
            } else {
                pending.append(segment.index)
            }
        }

        plannedSegments[id] = segments
        pendingSegments[id] = pending
        inFlightSegments[id] = 0
        recordConcurrency[id] = max(1, concurrency)

        var updated = record
        updated.totalBytes = totalBytes > 0 ? totalBytes : nil
        updated.segmentCount = segments.count
        updated.threadCount = max(1, concurrency)
        updated.receivedBytes = onDisk
        if totalBytes > 0 {
            updated.progress = min(Double(onDisk) / Double(totalBytes), 1)
        }
        updated.status = .downloading
        store.updateDownload(updated)

        transfers[id] = TransferStats(
            bytesReceived: onDisk,
            totalBytes: max(totalBytes, 0)
        )
        speedMeters[id] = nil

        pumpSegments(recordID: id, token: token)
        startProgressTimerIfNeeded()
    }

    /// 在并发上限内继续取分片开工；全部完成时收尾。
    func pumpSegments(recordID: UUID, token: UUID) {
        guard isCurrentRun(recordID, token: token) else { return }
        guard let segments = plannedSegments[recordID] else { return }

        let limit = recordConcurrency[recordID] ?? 1

        while (inFlightSegments[recordID] ?? 0) < limit {
            guard var queue = pendingSegments[recordID], !queue.isEmpty else { break }

            let index = queue.removeFirst()
            pendingSegments[recordID] = queue

            guard index < segments.count else { continue }
            startSegment(recordID: recordID, token: token, segment: segments[index], index: index)
        }

        if (pendingSegments[recordID] ?? []).isEmpty, (inFlightSegments[recordID] ?? 0) == 0 {
            callbackRegistry.beginWork()
            Task {
                defer { callbackRegistry.endWork() }
                await finishIfComplete(recordID: recordID, token: token)
            }
        }
    }

    func startSegment(recordID: UUID, token: UUID, segment: DownloadSegment, index: Int) {
        guard isCurrentRun(recordID, token: token) else { return }
        guard let record = store.downloads.first(where: { $0.id == recordID }),
              record.status == .downloading else { return }

        let partsDirectory = DownloadStorage.partsDirectory(for: recordID)
        let partURL = DownloadStorage.partURL(in: partsDirectory, index: index)
        let existing = segment.length > 0
            ? min(DownloadStorage.fileSize(at: partURL), segment.length)
            : 0

        guard let gate = runGuards[recordID], let resource = record.resourceIdentity else { return }
        guard segment.length <= 0 || existing < segment.length else {
            abort(id: recordID, token: token, message: DownloadRequestError.invalidRange.localizedDescription); return
        }
        let snapshot = requestContext(for: record)
        let requestRange: ClosedRange<Int64>? = segment.length > 0
            ? (segment.start + existing)...(segment.start + segment.length - 1) : nil
        do {
            var request = try snapshot.applying(to: resource.finalURL, generation: credentialGeneration)
            request.allowsCellularAccess = allowsCellularDownloads
            if let requestRange {
                request.setValue("bytes=\(requestRange.lowerBound)-\(requestRange.upperBound)", forHTTPHeaderField: "Range")
                request.setValue(resource.strongETag, forHTTPHeaderField: "If-Range")
            }
            // Background sessions do not guarantee per-hop redirect delegation. Scoped credentials
            // therefore use the foreground delegate that rebuilds every redirected request.
            let selectedSession = snapshot.requiresRedirectFiltering ? foregroundSession : downloadSession
            let task = selectedSession.downloadTask(with: request)
            let identity = DownloadTaskIdentity(recordID: recordID, runToken: token, segmentIndex: index,
                                                kind: "http", nonce: UUID())
            task.taskDescription = identity.description
            let key = DownloadTaskKey(session: selectedSession, task: task)
            contexts[key] = SegmentContext(recordID: recordID, runToken: token, segmentIndex: index,
                partURL: partURL, alreadyWritten: existing, task: task, identity: identity,
                resource: resource, range: requestRange, requestContext: snapshot)
            callbackRegistry.register(.init(identity: identity, gate: gate), key: key)
            inFlightSegments[recordID, default: 0] += 1
            task.resume()
        } catch { abort(id: recordID, token: token, message: error.localizedDescription) }
    }

    func resetScheduling(for id: UUID) {
        pendingSegments.removeValue(forKey: id)
        inFlightSegments.removeValue(forKey: id)
        recordConcurrency.removeValue(forKey: id)
        hlsProgress.removeValue(forKey: id)
        plannedSegments.removeValue(forKey: id)
        completedSegments.removeValue(forKey: id)
    }
}
