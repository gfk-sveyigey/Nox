import Foundation
import XCTest
import NoxCore

final class CommitAndGenerationTests: XCTestCase {
    private func sandbox() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("NoxQuality-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    func testSameNamePublicationsPreserveExistingFileAndBindDifferentBytes() throws {
        let root = try sandbox()
        let documents = root.appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        let original = documents.appendingPathComponent("same.mp4")
        try Data([9, 8, 7]).write(to: original)
        let firstSource = root.appendingPathComponent("first.part")
        let secondSource = root.appendingPathComponent("second.part")
        try Data([1, 2, 3, 4]).write(to: firstSource)
        try Data([4, 3, 2, 1]).write(to: secondSource)
        let store = DownloadCommitStore(root: root.appendingPathComponent("Journal"), documents: documents, stagingRoot: root.appendingPathComponent("Staging"))
        let first = try store.publish(recordID: UUID(), source: firstSource, proposedFilename: "same.mp4")
        let second = try store.publish(recordID: UUID(), source: secondSource, proposedFilename: "same.mp4")
        XCTAssertNotEqual(first.filename, second.filename)
        XCTAssertNotEqual(first.sha256, second.sha256)
        XCTAssertEqual(try Data(contentsOf: original), Data([9, 8, 7]))
        XCTAssertEqual(try Data(contentsOf: documents.appendingPathComponent(first.filename)), Data([1, 2, 3, 4]))
        XCTAssertEqual(try Data(contentsOf: documents.appendingPathComponent(second.filename)), Data([4, 3, 2, 1]))
        try store.delete(first.recordID)
        XCTAssertEqual(try Data(contentsOf: documents.appendingPathComponent(second.filename)), Data([4, 3, 2, 1]))
    }

    func testPublishedButUnacknowledgedFileRecoversWithoutSecondCopy() throws {
        let root = try sandbox()
        let source = root.appendingPathComponent("staged.part")
        try Data([0, 1, 2, 3]).write(to: source)
        let documents = root.appendingPathComponent("Documents")
        let store = DownloadCommitStore(root: root.appendingPathComponent("Journal"), documents: documents, stagingRoot: root.appendingPathComponent("Staging"))
        let id = UUID()
        let published = try store.publish(recordID: id, source: source, proposedFilename: "fixture.mp4")
        XCTAssertTrue(store.hasPending(id))
        let afterRestart = DownloadCommitStore(root: store.root, documents: documents, stagingRoot: store.stagingRoot)
        XCTAssertEqual(try afterRestart.recover(recordID: id), published)
        XCTAssertEqual(try afterRestart.publish(recordID: id, source: source, proposedFilename: "fixture.mp4"), published)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: documents.path).count, 1)
        try afterRestart.acknowledge(id)
        XCTAssertFalse(afterRestart.hasPending(id))
    }

    func testDeletedRecordCannotBeRepublishedByLateCompletion() throws {
        let root = try sandbox()
        let source = root.appendingPathComponent("staged.part")
        try Data([1, 3, 5]).write(to: source)
        let documents = root.appendingPathComponent("Documents")
        let store = DownloadCommitStore(root: root.appendingPathComponent("Journal"), documents: documents, stagingRoot: root.appendingPathComponent("Staging"))
        let id = UUID()
        _ = try store.publish(recordID: id, source: source, proposedFilename: "fixture.mp4")
        try store.delete(id)
        XCTAssertThrowsError(try store.publish(recordID: id, source: source, proposedFilename: "fixture.mp4"))
        XCTAssertNil(try store.recover(recordID: id))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: documents.path), [])
    }

    func testInvalidatedGenerationCannotWriteOrCleanNewGenerationFiles() throws {
        let root = try sandbox()
        let id = UUID()
        let old = DownloadRunGuard(recordID: id, token: UUID())
        let current = DownloadRunGuard(recordID: id, token: UUID())
        let file = root.appendingPathComponent("current.part")
        old.invalidate()
        try current.access { try Data([2, 4, 6]).write(to: file) }
        XCTAssertThrowsError(try old.access { try Data([9]).write(to: file) })
        XCTAssertThrowsError(try old.access { try FileManager.default.removeItem(at: file) })
        XCTAssertEqual(try Data(contentsOf: file), Data([2, 4, 6]))
    }

    func testInvalidatedGenerationCannotAppendOrRecreateMergedOutput() throws {
        let root = try sandbox()
        let source = root.appendingPathComponent("source.part")
        let destination = root.appendingPathComponent("output.part")
        try Data([1, 2, 3]).write(to: source)
        try Data([9, 8]).write(to: destination)
        let old = DownloadRunGuard(recordID: UUID(), token: UUID())
        old.invalidate()
        XCTAssertFalse(DownloadStorage.append(source, to: destination, runGuard: old))
        XCTAssertThrowsError(try DownloadStorage.concatenate([source], into: destination, runGuard: old))
        XCTAssertEqual(try Data(contentsOf: destination), Data([9, 8]))
        let current = DownloadRunGuard(recordID: old.recordID, token: UUID())
        XCTAssertTrue(DownloadStorage.append(source, to: destination, runGuard: current))
        XCTAssertEqual(try Data(contentsOf: destination), Data([9, 8, 1, 2, 3]))
    }

    func testConcurrentSameNamePublicationsProduceIndependentFiles() throws {
        let root = try sandbox()
        let sources = [root.appendingPathComponent("first.part"), root.appendingPathComponent("second.part")]
        try Data([1, 2, 3]).write(to: sources[0])
        try Data([3, 2, 1]).write(to: sources[1])
        let documents = root.appendingPathComponent("Documents")
        let journal = root.appendingPathComponent("Journal")
        let results = CommitResults()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "NoxQuality.commit", attributes: .concurrent)
        for source in sources {
            group.enter()
            queue.async {
                defer { group.leave() }
                started.signal()
                guard release.wait(timeout: .now() + 5) == .success else { return }
                do {
                    let entry = try DownloadCommitStore(root: journal, documents: documents, stagingRoot: root.appendingPathComponent("Staging"))
                        .publish(recordID: UUID(), source: source, proposedFilename: "same.mp4")
                    results.append(entry)
                } catch { results.recordFailure() }
            }
        }
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
        release.signal()
        release.signal()
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        let entries = results.entries
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(results.failures, 0)
        XCTAssertEqual(Set(entries.map(\.filename)).count, 2)
        let contents = try entries.map { try Data(contentsOf: documents.appendingPathComponent($0.filename)) }
        XCTAssertEqual(Set(contents), Set([Data([1, 2, 3]), Data([3, 2, 1])]))
    }

    func testInterruptedPublicationRecoversAtBothDurableCheckpoints() throws {
        enum InjectedFailure: Error { case stop }
        let checkpoints: [DownloadCommitStore.PublicationCheckpoint] = [.journalDurable, .outputPublished]
        for failurePoint in checkpoints {
            let root = try sandbox()
            let staging = root.appendingPathComponent("Staging")
            let id = UUID()
            let recordStaging = staging.appendingPathComponent(id.uuidString)
            try FileManager.default.createDirectory(at: recordStaging, withIntermediateDirectories: true)
            let source = recordStaging.appendingPathComponent("fixture.part")
            try Data([2, 7, 1, 8]).write(to: source)
            let documents = root.appendingPathComponent("Documents")
            var store = DownloadCommitStore(root: root.appendingPathComponent("Journal"), documents: documents, stagingRoot: staging)
            store.checkpoint = { point in
                switch (failurePoint, point) {
                case (.journalDurable, .journalDurable), (.outputPublished, .outputPublished): throw InjectedFailure.stop
                default: break
                }
            }
            XCTAssertThrowsError(try store.publish(recordID: id, source: source, proposedFilename: "fixture.mp4"))
            let restarted = DownloadCommitStore(root: store.root, documents: documents, stagingRoot: staging)
            let recovered = try XCTUnwrap(restarted.recover(recordID: id))
            XCTAssertEqual(try Data(contentsOf: documents.appendingPathComponent(recovered.filename)), Data([2, 7, 1, 8]))
            XCTAssertEqual(try restarted.recover(recordID: id), recovered)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: documents.path).count, 1)
            XCTAssertTrue(restarted.hasPending(id))
            try restarted.acknowledge(id)
            XCTAssertFalse(restarted.hasPending(id))
        }
    }
}

private final class CommitResults: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [DownloadCommitStore.Entry] = []
    private var failureCount = 0
    var entries: [DownloadCommitStore.Entry] { lock.lock(); defer { lock.unlock() }; return stored }
    var failures: Int { lock.lock(); defer { lock.unlock() }; return failureCount }
    func append(_ entry: DownloadCommitStore.Entry) { lock.lock(); defer { lock.unlock() }; stored.append(entry) }
    func recordFailure() { lock.lock(); defer { lock.unlock() }; failureCount += 1 }
}
