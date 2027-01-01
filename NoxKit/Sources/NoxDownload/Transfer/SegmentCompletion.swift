import Foundation
import NoxCore

extension DownloadManager {
    public nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                        didFinishDownloadingTo location: URL) {
        let key = DownloadTaskKey(session: session, task: downloadTask)
        guard let entry = callbackRegistry.lookup(key, description: downloadTask.taskDescription) else { return }
        callbackRegistry.beginWork()
        guard let response = downloadTask.response as? HTTPURLResponse else {
            Task { @MainActor in
                defer { self.callbackRegistry.endWork() }
                self.failResponse(key: key, identity: entry.identity, error: DownloadRequestError.invalidResponse)
            }
            return
        }
        let stage = fileLocations.stagingDirectory(for: entry.identity.recordID)
            .appendingPathComponent("response-\(entry.identity.runToken)-\(entry.identity.nonce).part")
        do {
            try entry.gate.access {
                try FileManager.default.createDirectory(at: stage.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            guard DownloadStorage.append(location, to: stage, runGuard: entry.gate) else { throw DownloadRequestError.invalidResponse }
            Task { @MainActor in
                defer { self.callbackRegistry.endWork() }
                await self.completeResponse(key: key, identity: entry.identity, stage: stage, response: response)
            }
        } catch {
            Task { @MainActor in
                defer { self.callbackRegistry.endWork() }
                self.failResponse(key: key, identity: entry.identity, error: error)
            }
        }
    }

    func completeResponse(key: DownloadTaskKey, identity: DownloadTaskIdentity, stage: URL, response: HTTPURLResponse) async {
        guard isCurrentRun(identity.recordID, token: identity.runToken), let gate = runGuards[identity.recordID] else { return }
        defer { try? gate.access { try? FileManager.default.removeItem(at: stage) } }
        if let context = hlsSegmentContexts.removeValue(forKey: key) {
            callbackRegistry.remove(key)
            guard context.identity == identity else { context.continuation.resume(throwing: CancellationError()); return }
            do {
                let size = DownloadStorage.fileSize(at: stage)
                guard response.statusCode == 200, size > 0, size <= 64 * 1024 * 1024,
                      !(response.mimeType ?? "").lowercased().contains("html"),
                      !(response.mimeType ?? "").lowercased().contains("json") else { throw DownloadRequestError.invalidMedia }
                if response.expectedContentLength >= 0, size != response.expectedContentLength { throw DownloadRequestError.invalidResponse }
                let data = try gate.access { try Data(contentsOf: stage) }
                let ticket = DownloadWorkTicket(registry: callbackRegistry)
                ticket.begin()
                context.continuation.resume(returning: HLSLoadedSegment(data: data, ticket: ticket))
            } catch { context.continuation.resume(throwing: error) }
            return
        }
        guard let context = contexts.removeValue(forKey: key), context.identity == identity,
              let record = store.downloads.first(where: { $0.id == identity.recordID }) else { return }
        callbackRegistry.remove(key)
        do {
            try DownloadResponseValidation.validate(response, bytes: DownloadStorage.fileSize(at: stage), identity: context.resource,
                range: context.range, allowsHTML: record.metadata?.isWebpageDownload == true || record.metadata?.allowsHTMLResponse == true)
            // A ranged response is only accepted after its exact representation/interval was checked.
            let appended = await Task.detached(priority: .utility) {
                DownloadStorage.append(stage, to: context.partURL, runGuard: gate)
            }.value
            guard isCurrentRun(identity.recordID, token: identity.runToken) else { return }
            guard appended else { throw DownloadRequestError.invalidResponse }
            if let segments = plannedSegments[identity.recordID], context.segmentIndex < segments.count {
                let planned = segments[context.segmentIndex]
                if planned.length > 0, DownloadStorage.fileSize(at: context.partURL) != planned.length {
                    throw DownloadRequestError.invalidRange
                }
            }
            inFlightSegments[identity.recordID] = max(0, (inFlightSegments[identity.recordID] ?? 1) - 1)
            completedSegments[identity.recordID, default: []].insert(identity.segmentIndex)
            publishProgressIfNeeded()
            pumpSegments(recordID: identity.recordID, token: identity.runToken)
        } catch {
            guard isCurrentRun(identity.recordID, token: identity.runToken) else { return }
            // Bad/short partial bytes must never become a trusted checkpoint on retry.
            try? gate.access { try? FileManager.default.removeItem(at: context.partURL) }
            abort(id: identity.recordID, token: identity.runToken, message: error.localizedDescription)
        }
    }

    func failResponse(key: DownloadTaskKey, identity: DownloadTaskIdentity, error: Error) {
        guard isCurrentRun(identity.recordID, token: identity.runToken) else { return }
        callbackRegistry.remove(key)
        if let context = hlsSegmentContexts.removeValue(forKey: key) {
            context.continuation.resume(throwing: error); return
        }
        guard contexts.removeValue(forKey: key)?.identity == identity else { return }
        abort(id: identity.recordID, token: identity.runToken, message: downloadErrorMessage(for: error))
    }

    func finishIfComplete(recordID: UUID, token: UUID) async {
        guard isCurrentRun(recordID, token: token), let segments = plannedSegments[recordID], !segments.isEmpty else { return }
        let directory = DownloadStorage.partsDirectory(for: recordID)
        guard segments.allSatisfy({ segment in
            let size = DownloadStorage.fileSize(at: DownloadStorage.partURL(in: directory, index: segment.index))
            return segment.length > 0 ? size == segment.length : (size > 0 && completedSegments[recordID]?.contains(segment.index) == true)
        }) else {
            abort(id: recordID, token: token, message: L("Download parts are missing or have an unexpected length."))
            return
        }
        await assemble(recordID: recordID, token: token, segments: segments, partsDirectory: directory)
    }

    public nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let key = DownloadTaskKey(session: session, task: downloadTask)
        guard let entry = callbackRegistry.lookup(key, description: downloadTask.taskDescription) else { return }
        if entry.identity.kind == "hls", totalBytesWritten > 64 * 1024 * 1024 { downloadTask.cancel() }
        callbackRegistry.beginWork()
        Task { @MainActor in
            defer { self.callbackRegistry.endWork() }
            self.publishProgressIfNeeded()
        }
    }

    public nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let key = DownloadTaskKey(session: session, task: task)
        guard let entry = callbackRegistry.lookup(key, description: task.taskDescription) else { return }
        callbackRegistry.beginWork()
        Task { @MainActor in
            defer { self.callbackRegistry.endWork() }
            self.failResponse(key: key, identity: entry.identity, error: error)
        }
    }

    public nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                                        completionHandler: @escaping (URLRequest?) -> Void) {
        let key = DownloadTaskKey(session: session, task: task)
        guard let entry = callbackRegistry.lookup(key, description: task.taskDescription) else { completionHandler(nil); return }
        callbackRegistry.beginWork()
        Task { @MainActor in
            defer { self.callbackRegistry.endWork() }
            guard self.isCurrentRun(entry.identity.recordID, token: entry.identity.runToken), let url = request.url,
                  !(response.url?.scheme == "https" && url.scheme != "https"),
                  let snapshot = self.contexts[key]?.requestContext ?? self.hlsSegmentContexts[key]?.requestContext else {
                completionHandler(nil); return
            }
            do {
                var next = try snapshot.applying(to: url, generation: self.credentialGeneration)
                next.allowsCellularAccess = self.allowsCellularDownloads
                if let context = self.contexts[key], let range = context.range {
                    next.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
                    next.setValue(context.resource.strongETag, forHTTPHeaderField: "If-Range")
                }
                completionHandler(next)
            } catch { completionHandler(nil) }
        }
    }

    public nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                        didReceive challenge: URLAuthenticationChallenge,
                                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }

    public nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard session.configuration.identifier == "com.aholic.nox.downloads" else { return }
        Task { @MainActor in
            self.backgroundEventsFinished = true
            let waiters = self.eventWaiters; self.eventWaiters.removeAll()
            waiters.forEach { $0.resume() }
            await self.finishBackgroundEvents(identifier: "com.aholic.nox.downloads")
        }
    }
}
