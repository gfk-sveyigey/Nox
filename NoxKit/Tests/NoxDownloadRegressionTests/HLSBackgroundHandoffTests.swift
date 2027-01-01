import XCTest
import Combine
import Foundation
import NoxCore
@testable import NoxDownload

private final class HandoffCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    @discardableResult func increment() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

private actor HLSParentBarrier {
    private var result: Result<Void, Error>?
    private var waiter: CheckedContinuation<Void, Error>?
    func wait() async throws {
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if let result { continuation.resume(with: result) } else { waiter = continuation }
            }
        } onCancel: { Task { await self.finish(.failure(CancellationError())) } }
    }
    func finish(_ result: Result<Void, Error>) {
        guard self.result == nil else { return }
        self.result = result
        let continuation = waiter; waiter = nil
        continuation?.resume(with: result)
    }
}

// Terminal handling must be observable even when the production run has already been cancelled.
private actor HLSTerminalBarrier {
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func wait() async {
        await withCheckedContinuation { continuation in
            if released { continuation.resume() } else { waiter = continuation }
        }
    }
    func release() {
        released = true
        let continuation = waiter; waiter = nil
        continuation?.resume()
    }
}

/// Uses the production disk snapshot store, with no UserDefaults or real sandbox locations.
@MainActor
private final class HLSRecordFixture: DownloadStateStore {
    @Published var downloads: [DownloadRecord] = []
    var downloadsPublisher: AnyPublisher<[DownloadRecord], Never> { $downloads.eraseToAnyPublisher() }
    let records: DownloadRecordStore
    var downloadCredentialGeneration = UUID()
    let experimentalMultiThreadDownload = false
    let multiThreadSegmentCount = 2
    let m3u8SegmentConcurrency = 2
    let maxConcurrentDownloads = 1
    let downloadNetworkMode: DownloadNetworkMode = .wifiOnly
    let minFreeDiskSpace: Int64 = 0
    var keepAliveMode: KeepAliveMode = .off
    var keepAliveSilentAudioFallback = false
    var keepAliveNotifications = false
    var downloadCompletionNotifications = false
    var showsTaskNames = false
    var customLiveActivityEnabled = false
    var customLiveActivityDuringContinuedProcessing = false
    var auxiliaryPictureInPictureEnabled = false
    var keepAliveLifetime: KeepAliveLifetime = .followTasks
    var pipCoexistenceFallback: PiPCoexistenceFallback = .stop
    var pipWindowHeight: Double = 100
    var verboseLogging = false
    init(directory: URL) { records = DownloadRecordStore(directory: directory) }
    func addDownload(_ record: DownloadRecord) { downloads.append(record); persist() }
    func updateDownload(_ record: DownloadRecord, persist: Bool) {
        if let index = downloads.firstIndex(where: { $0.id == record.id }) { downloads[index] = record }
        if persist { self.persist() }
    }
    func removeDownload(_ record: DownloadRecord) { downloads.removeAll { $0.id == record.id }; persist() }
    func clearFinishedDownloads() { downloads.removeAll { $0.status == .finished }; persist() }
    func revokeDownloadCredentials() -> Bool { downloadCredentialGeneration = UUID(); return persistDownloadsReliably() }
    func persistDownloadsReliably() -> Bool {
        records.saveGeneration(downloadCredentialGeneration) && records.save(downloads, generation: downloadCredentialGeneration)
    }
    func persist() { _ = persistDownloadsReliably() }
}

final class HLSBackgroundHandoffTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("NoxHLSHandoff-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    private enum Exit: Sendable { case success, parentFailure, cancelled, mergeFailure, segmentFailure }
    private enum Injected: Error { case parentFailure }

    @MainActor
    private func exerciseHandoff(_ exit: Exit) async throws {
        let expected: DownloadStatus
        let producesPart: Bool
        switch exit {
        case .success: expected = .finished; producesPart = true
        case .cancelled: expected = .paused; producesPart = true
        case .parentFailure, .mergeFailure: expected = .failed; producesPart = true
        case .segmentFailure: expected = .failed; producesPart = false
        }
        let locations = DownloadFileLocations(partsRoot: root.appendingPathComponent("Parts"),
            stagingRoot: root.appendingPathComponent("Staging"), commitsRoot: root.appendingPathComponent("Commits"),
            documents: root.appendingPathComponent("Documents"))
        let store = HLSRecordFixture(directory: root.appendingPathComponent("Records"))
        let manager = DownloadManager(store: store, startsAutomatically: false, fileLocations: locations)
        // Seed the completed attachment prerequisite; event delivery is controlled below.
        // Keep automatic queue reconciliation disabled while driving the real HLS run with URLProtocol bytes.
        manager.attachmentTask = Task {}
        let session = URLSession(configuration: DownloadFixtureProtocol.configuration(), delegate: manager, delegateQueue: nil)
        manager.session = session
        let eventSession = URLSession(configuration: .background(withIdentifier: "com.aholic.nox.downloads"),
                                      delegate: manager, delegateQueue: nil)
        let barrier = HLSParentBarrier()
        let terminalBarrier = HLSTerminalBarrier()
        let parentPaused = expectation(description: "parent is outside group.next")
        let childReady = producesPart ? expectation(description: "last child returned from fetchPart after writing") : nil
        let failurePaused: XCTestExpectation?
        if case .success = exit { failurePaused = nil }
        else { failurePaused = expectation(description: "downloader unwound before MainActor terminal handling") }
        let drainObserved = expectation(description: "didFinishEvents inspected pending ownership")
        let runFinished = expectation(description: "HLS run finished")
        let completion = expectation(description: "system completion after drain")
        completion.assertForOverFulfill = true
        let polls = HandoffCounter(), completions = HandoffCounter(), runs = HandoffCounter(), requests = HandoffCounter()
        var payload = Data()
        for index in 0..<3 {
            payload.append(contentsOf: [0x47, 0x40, 0x00, 0x10 | UInt8(index)])
            payload.append(Data(repeating: 7, count: 184))
        }
        let media = payload
        let source = URL(string: "https://handoff.fixture.invalid/master.m3u8")!
        DownloadFixtureProtocol.install { request in
            if request.url?.path == "/master.m3u8" {
                return (200, [:], Data("#EXTM3U\n#EXTINF:1,\nlast.ts\n#EXT-X-ENDLIST\n".utf8))
            }
            requests.increment()
            if case .segmentFailure = exit { return (503, ["Content-Type": "video/mp2t"], media) }
            return (200, ["Content-Type": "video/mp2t", "Content-Length": String(media.count)], media)
        }
        let snapshot = DownloadRequestContext(sourcePageURL: nil, credentialGeneration: store.downloadCredentialGeneration)
        XCTAssertFalse(snapshot.requiresRedirectFiltering)
        XCTAssertEqual(store.keepAliveMode, .off)
        manager.makeHLSDownloader = { concurrency, cellular, loader in
            XCTAssertNotNil(loader, "The production .off branch must select fetchHLSSegment")
            return HLSDownloader(concurrency: concurrency, allowsCellularAccess: cellular, segmentLoader: loader,
                partsRoot: locations.partsRoot, stagingRoot: locations.stagingRoot,
                configuration: DownloadFixtureProtocol.configuration, handoffHooks: .init(beforeConsumingParts: {
                    parentPaused.fulfill()
                    try await barrier.wait()
                }, partReady: { index in
                    XCTAssertEqual(index, 0)
                    childReady?.fulfill()
                }, beforeFailureHandling: { terminalTicket in
                    XCTAssertTrue(terminalTicket.isActive, "Terminal ownership must survive downloader unwind independently of progress callbacks")
                    failurePaused?.fulfill()
                    if failurePaused != nil { await terminalBarrier.wait() }
                }))
        }
        manager.downloadWorkDidPoll = { [weak manager] pending in
            guard manager?.backgroundEventsFinished == true, polls.increment() == 1 else { return }
            XCTAssertGreaterThan(pending, 0, "Queued delivery or terminal handling must still own drain work")
            drainObserved.fulfill()
        }
        var record = DownloadRecord(title: "handoff", quality: "fixture", format: "m3u8", sourceURL: source)
        record.metadata = DownloadMetadata()
        record.metadata?.requestContext = snapshot
        store.addDownload(record)
        let id = record.id, token = UUID()
        let recordsURL = store.records.directory.appendingPathComponent("downloads.json")
        BackgroundSessionEvents.shared.store(identifier: "com.aholic.nox.downloads") {
            do {
                let snapshot = try JSONDecoder().decode(DownloadRecordStore.Snapshot.self, from: Data(contentsOf: recordsURL))
                let durable = try XCTUnwrap(snapshot.records.first(where: { $0.id == id }))
                XCTAssertEqual(snapshot.generation, store.downloadCredentialGeneration)
                XCTAssertEqual(durable.sourceURL, source)
                XCTAssertEqual(durable.status, expected, "The terminal record must be durable at system completion")
                let reopened = DownloadRecordStore(directory: store.records.directory)
                    .load(legacyData: nil, generation: store.downloadCredentialGeneration)
                XCTAssertEqual(reopened.records.first(where: { $0.id == id })?.status, expected)
                XCTAssertEqual(store.downloads.first(where: { $0.id == id })?.status, expected)
                XCTAssertFalse(locations.commits.hasPending(id), "Publication journal handling precedes completion")
                if expected == .failed {
                    XCTAssertFalse((durable.errorMessage ?? "").isEmpty, "This run's error must already be on disk")
                    XCTAssertEqual(durable.errorMessage, store.downloads.first(where: { $0.id == id })?.errorMessage)
                } else { XCTAssertNil(durable.errorMessage) }
                if case .success = exit {
                    let output = try XCTUnwrap(durable.fileURL)
                    XCTAssertEqual(output.deletingLastPathComponent().path, locations.documents.path)
                    XCTAssertEqual(try Data(contentsOf: output), media)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: locations.partsDirectory(for: id).path))
                    XCTAssertFalse(FileManager.default.fileExists(atPath: locations.stagingDirectory(for: id).path))
                } else {
                    XCTAssertNil(durable.fileURL)
                    XCTAssertTrue(((try? FileManager.default.contentsOfDirectory(atPath: locations.documents.path)) ?? []).isEmpty)
                    let retainedPart = DownloadStorage.partURL(in: locations.partsDirectory(for: id), index: 0)
                    switch exit {
                    case .parentFailure, .cancelled: XCTAssertEqual(try Data(contentsOf: retainedPart), media)
                    case .mergeFailure, .segmentFailure: XCTAssertFalse(FileManager.default.fileExists(atPath: retainedPart.path))
                    case .success: break
                    }
                }
            } catch {
                XCTFail("System completion ran before a readable terminal record existed: \(error)")
            }
            completions.increment(); completion.fulfill()
        }
        manager.runTokens[id] = token
        manager.runGuards[id] = DownloadRunGuard(recordID: id, token: token)
        manager.activeIDs.insert(id)
        let run = Task {
            await manager.beginHLS(record, token: token)
            runs.increment(); runFinished.fulfill()
        }
        manager.slotTasks[id] = run
        defer {
            run.cancel()
            Task { await barrier.finish(.success(())); await terminalBarrier.release() }
            manager.downloadWorkDidPoll = nil
            manager.makeHLSDownloader = nil
            manager.stopProgressTimer()
            session.invalidateAndCancel()
            eventSession.invalidateAndCancel()
        }
        await fulfillment(of: [parentPaused] + (childReady.map { [$0] } ?? []), timeout: 3)
        let part = DownloadStorage.partURL(in: locations.partsDirectory(for: id), index: 0)
        if producesPart {
            XCTAssertEqual(try Data(contentsOf: part), media)
            XCTAssertEqual(manager.hlsProgress[id]?.completed, 0, "The parent has not consumed the final result")
            XCTAssertTrue(manager.hlsSegmentContexts.isEmpty, "The real delegate has delivered the segment")
            XCTAssertEqual(manager.callbackRegistry.pendingWork, 1, "Only the queued result owns work after fetchPart returns")
        }
        XCTAssertEqual(store.downloads.first?.status, .downloading)
        XCTAssertFalse(FileManager.default.fileExists(atPath: locations.stagingDirectory(for: id).appendingPathComponent("merged.mp4").path))
        switch exit {
        case .success:
            manager.urlSessionDidFinishEvents(forBackgroundURLSession: eventSession)
            await fulfillment(of: [drainObserved], timeout: 3)
            XCTAssertTrue(manager.backgroundEventsFinished)
            XCTAssertEqual(completions.value, 0)
            await barrier.finish(.success(()))
        case .parentFailure: await barrier.finish(.failure(Injected.parentFailure))
        case .cancelled:
            manager.pause(store.downloads[0])
        case .mergeFailure:
            try FileManager.default.removeItem(at: part)
            await barrier.finish(.success(()))
        case .segmentFailure:
            await barrier.finish(.success(()))
        }
        if let failurePaused {
            await fulfillment(of: [failurePaused], timeout: 5)
            // No abort has run, and all downloader/group/merge scopes have already unwound.
            let beforeHandling: DownloadStatus
            if case .cancelled = exit { beforeHandling = .paused } else { beforeHandling = .downloading }
            XCTAssertEqual(store.downloads.first?.status, beforeHandling)
            XCTAssertNil(store.downloads.first?.errorMessage)
            XCTAssertEqual(try JSONDecoder().decode(DownloadRecordStore.Snapshot.self,
                from: Data(contentsOf: recordsURL)).records.first?.status, beforeHandling)
            XCTAssertTrue(manager.hlsSegmentContexts.isEmpty)
            if case .cancelled = exit {
                XCTAssertNil(manager.runTokens[id], "Pause invalidated the old run before its catch resumed")
                XCTAssertNil(manager.runGuards[id])
            }
            XCTAssertGreaterThan(manager.callbackRegistry.pendingWork, 0, "Terminal handling owns the unwound run")
            XCTAssertEqual(runs.value, 0)
            manager.urlSessionDidFinishEvents(forBackgroundURLSession: eventSession)
            await fulfillment(of: [drainObserved], timeout: 3)
            XCTAssertTrue(manager.backgroundEventsFinished)
            XCTAssertEqual(completions.value, 0, "The real event drain cannot pass the terminal barrier")
            await terminalBarrier.release()
        }
        await fulfillment(of: [runFinished, completion], timeout: 3)
        XCTAssertEqual(runs.value, 1)
        XCTAssertEqual(completions.value, 1)
        XCTAssertEqual(manager.callbackRegistry.pendingWork, 0, "Consumed and discarded results must release ownership")
        if case .cancelled = exit {
            XCTAssertNil(manager.runTokens[id])
            XCTAssertNil(manager.runGuards[id])
        }
        if case .segmentFailure = exit { XCTAssertEqual(requests.value, 3, "All real delegate failures followed the production retry path") }
        XCTAssertEqual(store.downloads.first?.status, expected)
        let reopened = store.records.load(legacyData: nil, generation: store.downloadCredentialGeneration)
        XCTAssertEqual(reopened.records.first?.status, expected, "The HLS run leaves a durable terminal record")
        XCTAssertFalse(locations.commits.hasPending(id))
        if case .success = exit {
            let output = try XCTUnwrap(reopened.records.first?.fileURL)
            XCTAssertEqual(output.deletingLastPathComponent().path, locations.documents.path)
            XCTAssertEqual(try Data(contentsOf: output), media)
            XCTAssertFalse(FileManager.default.fileExists(atPath: locations.partsDirectory(for: id).path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: locations.stagingDirectory(for: id).path))
        } else {
            XCTAssertNil(reopened.records.first?.fileURL)
        }
        // Replaying the terminal signal cannot invoke an already consumed system completion again.
        if manager.callbackRegistry.pendingWork == 0 {
            await manager.finishBackgroundEvents(identifier: "com.aholic.nox.downloads")
            let mainQueueDrained = expectation(description: "replayed completion was dispatched")
            DispatchQueue.main.async { mainQueueDrained.fulfill() }
            await fulfillment(of: [mainQueueDrained], timeout: 2)
            XCTAssertEqual(completions.value, 1)
        }
    }

    @MainActor
    func testBackgroundEventsWaitForUnconsumedHLSPartAndDurablePublication() async throws {
        try await exerciseHandoff(.success)
    }

    @MainActor
    func testQueuedHLSResultReleasesOwnershipWhenParentThrows() async throws {
        try await exerciseHandoff(.parentFailure)
    }

    @MainActor
    func testQueuedHLSResultReleasesOwnershipWhenRunIsCancelled() async throws {
        try await exerciseHandoff(.cancelled)
    }

    @MainActor
    func testConsumedHLSResultReleasesOwnershipWhenMergeThrows() async throws {
        try await exerciseHandoff(.mergeFailure)
    }

    @MainActor
    func testBackgroundEventsWaitForHLSSegmentFailureAndDurableFailureRecord() async throws {
        try await exerciseHandoff(.segmentFailure)
    }
}
