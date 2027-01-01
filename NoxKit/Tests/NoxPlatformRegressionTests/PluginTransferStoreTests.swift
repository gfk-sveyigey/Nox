import Foundation
import XCTest
import NoxActivity
import NoxKeepAlive

final class PluginTransferStoreTests: XCTestCase {
    private var root: URL!
    private var store: PluginTransferStore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        store = PluginTransferStore(directoryURL: root.appendingPathComponent("inbox", isDirectory: true))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testDuplicatePendingBytesReuseURLAfterStoreRecreation() throws {
        let bytes = Data([0, 1, 255, 10])
        let first = try store.stage(bytes, source: "external-file")
        let recreated = PluginTransferStore(directoryURL: store.directoryURL)
        let second = try recreated.stage(bytes, source: "duplicate-scene-event")
        XCTAssertEqual(first, second)
        XCTAssertEqual(try Data(contentsOf: second), bytes)
        XCTAssertEqual(recreated.pendingURLs(), [first])
    }

    func testLegacyRawUUIDFilesRemainDiscoverable() throws {
        try FileManager.default.createDirectory(at: store.directoryURL, withIntermediateDirectories: true)
        let legacy = store.directoryURL.appendingPathComponent(UUID().uuidString + ".nxp")
        try Data([5, 6]).write(to: legacy, options: .atomic)
        XCTAssertEqual(store.pendingURLs(), [legacy])
        try store.acknowledgeImported(legacy)
        XCTAssertTrue(store.pendingURLs().isEmpty)
        XCTAssertTrue(store.isAcknowledged(legacy))
    }

    func testExplicitRetryIdentityCannotOverwriteDifferentBytes() throws {
        let identity = UUID()
        let url = try store.stage(Data([1]), identity: identity)
        XCTAssertEqual(try store.stage(Data([1]), identity: identity), url)
        XCTAssertThrowsError(try store.stage(Data([2]), identity: identity))
        XCTAssertEqual(try Data(contentsOf: url), Data([1]))
    }

    func testReceiptIsExplicitAndAcknowledgmentIsIdempotent() throws {
        let bytes = Data([7, 8])
        let url = try store.stage(bytes)
        XCTAssertFalse(store.isAcknowledged(url))
        XCTAssertEqual(store.pendingURLs(), [url])
        try store.acknowledgeImported(url)
        try store.acknowledgeImported(url)
        XCTAssertTrue(store.isAcknowledged(url, matching: bytes))
        XCTAssertFalse(store.isAcknowledged(url, matching: Data([9])))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testRecentSuccessfulImportAbsorbsDuplicateButAllowsLaterExplicitImport() throws {
        let start = Date(timeIntervalSince1970: 1000)
        let bytes = Data([3, 4])
        let url = try store.stage(bytes, now: start)
        try store.acknowledgeImported(url, now: start)
        XCTAssertThrowsError(try store.stage(bytes, now: start.addingTimeInterval(1)))
        let later = try store.stage(bytes, now: start.addingTimeInterval(6))
        XCTAssertNotEqual(later, url)
        XCTAssertEqual(try Data(contentsOf: later), bytes)
    }

    func testAckRejectsExternalSourceAndSymlink() throws {
        let external = root.appendingPathComponent(UUID().uuidString + ".nxp")
        let bytes = Data([1, 2, 3])
        try bytes.write(to: external)
        XCTAssertThrowsError(try store.acknowledgeImported(external))
        try FileManager.default.createDirectory(at: store.directoryURL, withIntermediateDirectories: true)
        let link = store.directoryURL.appendingPathComponent(UUID().uuidString + ".nxp")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)
        XCTAssertFalse(store.owns(link))
        XCTAssertFalse(store.pendingURLs().contains(link))
        XCTAssertThrowsError(try store.acknowledgeImported(link))
        XCTAssertEqual(try Data(contentsOf: external), bytes)
    }

    func testFailedReceiptWriteKeepsRetryableRawBytes() throws {
        let bytes = Data([6, 6, 6])
        let url = try store.stage(bytes)
        try Data([0]).write(to: store.directoryURL.appendingPathComponent(".receipts"))
        XCTAssertThrowsError(try store.acknowledgeImported(url))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(store.pendingURLs(), [url])
    }

    func testMetadataFailureStillRetainsPublishedBytesForRetry() throws {
        try FileManager.default.createDirectory(at: store.directoryURL, withIntermediateDirectories: true)
        try Data([0]).write(to: store.directoryURL.appendingPathComponent(".metadata"))
        let bytes = Data([8, 9])
        XCTAssertThrowsError(try store.stage(bytes))
        let pending = store.pendingURLs()
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(pending.first)), bytes)
        XCTAssertEqual(try store.stage(bytes), pending.first)
    }

    func testFailedItemDoesNotDiscardOtherBatchItems() throws {
        let identity = UUID()
        let first = try store.stage(Data([1]), identity: identity)
        XCTAssertThrowsError(try store.stage(Data([2]), identity: identity))
        let second = try store.stage(Data([3]))
        XCTAssertEqual(Set(store.pendingURLs()), Set([first, second]))
    }

    func testIndependentPrivateInboxWorksWithMissingSharedInbox() throws {
        let missingGroup = PluginTransferStore(directoryURL: root.appendingPathComponent("missing/group"))
        XCTAssertTrue(missingGroup.pendingURLs().isEmpty)
        let privateCopy = try store.stage(Data([4]))
        XCTAssertEqual(store.pendingURLs(), [privateCopy])
    }

    func testConcurrentWritersReuseOnePendingCopyWithoutOverwriting() throws {
        let bytes = Data([0, 255, 4, 16])
        let directory = store.directoryURL
        let finished = expectation(description: "all writers completed")
        finished.expectedFulfillmentCount = 12
        let lock = NSLock()
        var urls = [URL]()
        var failures = [Error]()
        for _ in 0..<12 {
            DispatchQueue.global().async {
                defer { finished.fulfill() }
                for _ in 0..<500 {
                    do {
                        let url = try PluginTransferStore(directoryURL: directory).stage(bytes)
                        lock.lock(); urls.append(url); lock.unlock()
                        return
                    } catch PluginTransferStore.TransferError.busy {
                        Thread.sleep(forTimeInterval: 0.002)
                    } catch {
                        lock.lock(); failures.append(error); lock.unlock()
                        return
                    }
                }
                lock.lock(); failures.append(PluginTransferStore.TransferError.busy); lock.unlock()
            }
        }
        wait(for: [finished], timeout: 5)
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(urls.count, 12)
        XCTAssertEqual(Set(urls).count, 1)
        XCTAssertEqual(store.pendingURLs().count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(urls.first)), bytes)
    }

    func testOldActivityContentDecodesWithoutExecutionStatus() throws {
        let json = Data("{\"progress\":0.5,\"activeCount\":1,\"downloadingCount\":1,\"bytesPerSecond\":4,\"currentTitle\":\"item\",\"updatedAt\":0}".utf8)
        let state = try JSONDecoder().decode(DownloadActivityAttributes.ContentState.self, from: json)
        XCTAssertNil(state.executionStatus)
        XCTAssertEqual(state.progress, 0.5)
    }
}
