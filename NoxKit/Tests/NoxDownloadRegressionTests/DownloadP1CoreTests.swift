import XCTest
import Foundation
import NoxCore
import NoxState
@testable import NoxDownload

final class DownloadP1CoreTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("NoxDownloadP1-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    private func file(_ name: String, _ contents: Data) throws -> URL {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url)
        return url
    }
    private func commitStore() -> DownloadCommitStore {
        .init(root: root.appendingPathComponent("Commits"), documents: root.appendingPathComponent("Documents"),
              stagingRoot: root.appendingPathComponent("Staging"))
    }
    private enum Injected: Error { case interruption }

    func testConcurrentSameNamesHaveDistinctBindingsAndNeverOverwriteExistingFile() throws {
        let store = commitStore()
        let a = try file("Staging/\(UUID())/a", Data("first representation".utf8))
        let b = try file("Staging/\(UUID())/b", Data("different representation".utf8))
        let existing = try file("Documents/video.mp4", Data("user file".utf8))
        let lock = NSLock()
        var entries: [DownloadCommitStore.Entry] = []
        var failures: [Error] = []
        DispatchQueue.concurrentPerform(iterations: 2) { index in
            do {
                let entry = try store.publish(recordID: UUID(), source: index == 0 ? a : b, proposedFilename: "video.mp4")
                lock.lock(); entries.append(entry); lock.unlock()
            } catch { lock.lock(); failures.append(error); lock.unlock() }
        }
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(Set(entries.map(\.filename)).count, 2)
        XCTAssertEqual(try Data(contentsOf: existing), Data("user file".utf8))
        XCTAssertEqual(Set(try entries.map { try Data(contentsOf: store.documents.appendingPathComponent($0.filename)) }),
                       Set([try Data(contentsOf: a), try Data(contentsOf: b)]))
    }

    func testRecoveryAtBothPublicationBoundariesAndAcknowledgement() throws {
        for boundary in [DownloadCommitStore.PublicationCheckpoint.journalDurable, .outputPublished] {
            let id = UUID()
            let source = try file("Staging/\(id)/merged.tmp", Data("complete payload".utf8))
            var store = commitStore()
            store.checkpoint = { point in
                if String(describing: point) == String(describing: boundary) { throw Injected.interruption }
            }
            XCTAssertThrowsError(try store.publish(recordID: id, source: source, proposedFilename: "name.mp4"))
            let reopened = commitStore()
            let recovered = try XCTUnwrap(reopened.recover(recordID: id))
            XCTAssertEqual(recovered.recordID, id)
            XCTAssertEqual(try Data(contentsOf: reopened.documents.appendingPathComponent(recovered.filename)), Data("complete payload".utf8))
            XCTAssertEqual(try reopened.recover(recordID: id), recovered)
            try reopened.acknowledge(id)
            XCTAssertFalse(reopened.hasPending(id))
        }
    }

    func testExistingMismatchedOutputCannotBeClaimedByRecovery() throws {
        let id = UUID(), store = commitStore()
        let source = try file("Staging/\(id)/merged.tmp", Data("trusted".utf8))
        let entry = try store.publish(recordID: id, source: source, proposedFilename: "result.bin")
        let destination = store.documents.appendingPathComponent(entry.filename)
        try FileManager.default.removeItem(at: destination)
        try Data("unrelated file".utf8).write(to: destination)
        XCTAssertThrowsError(try store.recover(recordID: id))
        XCTAssertEqual(try Data(contentsOf: destination), Data("unrelated file".utf8))
    }

    func testDeletionTombstonePreventsRepublishAndCancellationAllowsFreshAttempt() throws {
        let id = UUID(), store = commitStore()
        let source = try file("Staging/\(id)/merged.tmp", Data("complete".utf8))
        _ = try store.publish(recordID: id, source: source, proposedFilename: "file.bin")
        try store.withdrawPending(id)
        XCTAssertNil(try store.recover(recordID: id))
        _ = try store.publish(recordID: id, source: source, proposedFilename: "file.bin")
        try store.delete(id)
        XCTAssertNil(try store.recover(recordID: id))
        XCTAssertThrowsError(try store.publish(recordID: id, source: source, proposedFilename: "file.bin"))
    }

    func testInvalidatedGuardBlocksLateSuccessAndLateThrowCleanup() throws {
        let id = UUID(), old = DownloadRunGuard(recordID: UUID(), token: UUID())
        let target = try file("part", Data("old".utf8))
        old.invalidate()
        let next = DownloadRunGuard(recordID: id, token: UUID())
        try next.access { try Data("new run".utf8).write(to: target) }
        XCTAssertThrowsError(try old.access { try Data("late success".utf8).write(to: target) })
        do { throw Injected.interruption }
        catch { XCTAssertThrowsError(try old.access { try FileManager.default.removeItem(at: target) }) }
        XCTAssertEqual(try Data(contentsOf: target), Data("new run".utf8))
        let source = try file("source", Data("more".utf8))
        XCTAssertFalse(DownloadStorage.append(source, to: target, runGuard: old))
        XCTAssertThrowsError(try DownloadStorage.concatenate([source], into: target, resumableIdentity: "old", runGuard: old))
        XCTAssertEqual(try Data(contentsOf: target), Data("new run".utf8))
    }

    func testInvalidateWaitsForCurrentMutationThenRejectsSubsequentWrites() throws {
        let gate = DownloadRunGuard(recordID: UUID(), token: UUID())
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), invalidated = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            try? gate.access { entered.signal(); release.wait() }
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        DispatchQueue.global().async { gate.invalidate(); invalidated.signal() }
        XCTAssertEqual(invalidated.wait(timeout: .now() + 0.02), .timedOut)
        release.signal()
        XCTAssertEqual(invalidated.wait(timeout: .now() + 2), .success)
        XCTAssertThrowsError(try gate.check())
    }

    func testMergeCheckpointRejectsWrongOffsetAndTruncatesUncommittedTail() throws {
        let a = try file("a", Data("AAAA".utf8)), b = try file("b", Data("BBBB".utf8))
        let output = try file("merged", Data("AAAAuncommitted tail".utf8))
        let checkpoint = output.appendingPathExtension("merge-state")
        try JSONEncoder().encode(DownloadStorage.MergeCheckpoint(identity: "resource", partIndex: 1, offset: 4))
            .write(to: checkpoint)
        try DownloadStorage.concatenate([a, b], into: output, resumableIdentity: "resource")
        XCTAssertEqual(try Data(contentsOf: output), Data("AAAABBBB".utf8))
        try JSONEncoder().encode(DownloadStorage.MergeCheckpoint(identity: "resource", partIndex: 2, offset: 1))
            .write(to: checkpoint)
        try DownloadStorage.concatenate([a, b], into: output, resumableIdentity: "resource")
        XCTAssertEqual(try Data(contentsOf: output), Data("AAAABBBB".utf8))
    }

    func testSessionTaskAndRunIdentityRejectMismatchedOrWithdrawnCallbacks() throws {
        let first = URLSession(configuration: .ephemeral), second = URLSession(configuration: .ephemeral)
        defer { first.invalidateAndCancel(); second.invalidateAndCancel() }
        let url = URL(string: "https://fixture.invalid/file")!
        let a = first.downloadTask(with: url), b = second.downloadTask(with: url)
        let ka = DownloadTaskKey(session: first, task: a), kb = DownloadTaskKey(session: second, task: b)
        XCTAssertNotEqual(ka, kb)
        let identity = DownloadTaskIdentity(recordID: UUID(), runToken: UUID(), segmentIndex: 0, kind: "http", nonce: UUID())
        let other = DownloadTaskIdentity(recordID: identity.recordID, runToken: UUID(), segmentIndex: 0, kind: "http", nonce: UUID())
        let registry = DownloadCallbackRegistry()
        let gate = DownloadRunGuard(recordID: identity.recordID, token: identity.runToken)
        registry.register(.init(identity: identity, gate: gate), key: ka)
        XCTAssertNotNil(registry.lookup(ka, description: identity.description))
        XCTAssertNil(registry.lookup(kb, description: identity.description))
        XCTAssertNil(registry.lookup(ka, description: other.description))
        gate.invalidate(); registry.invalidate(identity.recordID)
        XCTAssertNil(registry.lookup(ka, description: identity.description))
    }

    func testScopedContextCookiesHeadersAndGenerationAtEachTarget() throws {
        let epoch = UUID(), origin = "https://media.fixture.invalid:443"
        let cookie = DownloadCookie(name: "session", value: "synthetic", domain: "fixture.invalid", path: "/media",
                                    isSecure: true, isHTTPOnly: true, isHostOnly: false, expires: Date(timeIntervalSince1970: 200))
        let context = DownloadRequestContext(sourcePageURL: nil, headers: [
            .init(name: "Authorization", value: "Bearer synthetic", allowedOrigins: [origin]),
            .init(name: "X-Secret", value: "blocked"), .init(name: "User-Agent", value: "Fixture/1")
        ], cookies: [cookie], credentialGeneration: epoch, cookieAllowedOrigins: [origin])
        let now = Date(timeIntervalSince1970: 100)
        let media = try context.applying(to: URL(string: origin + "/media/segment")!, generation: epoch, now: now)
        XCTAssertEqual(media.value(forHTTPHeaderField: "Cookie"), "session=synthetic")
        XCTAssertEqual(media.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic")
        XCTAssertNil(media.value(forHTTPHeaderField: "X-Secret"))
        for raw in ["https://other.fixture.invalid/media/a", origin + "/mediator", "http://media.fixture.invalid/media/a"] {
            let request = try context.applying(to: URL(string: raw)!, generation: epoch, now: now)
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            if !raw.hasPrefix(origin) { XCTAssertNil(request.value(forHTTPHeaderField: "Authorization")) }
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Fixture/1")
        }
        XCTAssertThrowsError(try context.applying(to: URL(string: origin)!, generation: UUID(), now: now))
        let expired = try context.applying(to: URL(string: origin + "/media/a")!, generation: epoch, now: Date(timeIntervalSince1970: 201))
        XCTAssertNil(expired.value(forHTTPHeaderField: "Cookie"))
        var noOrigins = context; noOrigins.cookieAllowedOrigins = []
        XCTAssertNil(try noOrigins.applying(to: URL(string: origin + "/media/a")!, generation: epoch, now: now).value(forHTTPHeaderField: "Cookie"))
        let hostOnly = DownloadCookie(name: "host", value: "v", domain: "fixture.invalid", isSecure: false, isHTTPOnly: false, isHostOnly: true)
        XCTAssertFalse(hostOnly.matches(URL(string: "https://media.fixture.invalid/")!))
        XCTAssertFalse(cookie.matches(URL(string: origin + "/media%2Fsegment")!, now: now))
    }

    func testHTTPExactRangeValidatorAndWholeResponseRules() throws {
        let url = URL(string: "https://fixture.invalid/file")!
        let resource = DownloadResourceIdentity(finalURL: url, strongETag: "\"v1\"", totalBytes: 8)
        func response(_ code: Int, _ headers: [String: String]) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
        }
        let headers = ["Content-Range": "bytes 4-7/8", "Content-Length": "4", "ETag": "\"v1\""]
        XCTAssertNoThrow(try DownloadResponseValidation.validate(response(206, headers), bytes: 4, identity: resource, range: 4...7, allowsHTML: false))
        for code in [200, 404, 416, 500] {
            XCTAssertThrowsError(try DownloadResponseValidation.validate(response(code, headers), bytes: 4, identity: resource, range: 4...7, allowsHTML: false))
        }
        for changed in [["Content-Range": "bytes 0-3/8", "ETag": "\"v1\""], ["Content-Range": "bytes 4-7/8", "ETag": "\"v2\""] ] {
            XCTAssertThrowsError(try DownloadResponseValidation.validate(response(206, changed), bytes: 4, identity: resource, range: 4...7, allowsHTML: false))
        }
        XCTAssertThrowsError(try DownloadResponseValidation.validate(response(206, headers), bytes: 3, identity: resource, range: 4...7, allowsHTML: false))
        XCTAssertFalse(DownloadResourceIdentity(finalURL: url, strongETag: nil, totalBytes: 8).permitsResume)
        XCTAssertNil(DownloadResourceIdentity.strongETag("W/\"v1\""))
        XCTAssertNil(DownloadResourceIdentity.strongETag("\"v1\",\"v2\""))
        XCTAssertNil(DownloadResourceIdentity.strongETag("\"contains space\""))
        XCTAssertEqual(DownloadResourceIdentity.strongETag("\"\""), "\"\"")
        XCTAssertNoThrow(try DownloadResponseValidation.validate(response(200, ["Content-Length": "8", "ETag": "\"v1\""]), bytes: 8, identity: resource, range: nil, allowsHTML: false))
        XCTAssertThrowsError(try DownloadResponseValidation.validate(response(200, ["Content-Type": "text/html"]), bytes: 8, identity: resource, range: nil, allowsHTML: false))
        let unknown = DownloadResourceIdentity(finalURL: url, strongETag: nil, totalBytes: nil)
        XCTAssertNoThrow(try DownloadResponseValidation.validate(response(200, [:]), bytes: 4, identity: unknown, range: nil, allowsHTML: false))
        XCTAssertThrowsError(try DownloadResponseValidation.validate(response(200, ["Content-Length": "8"]), bytes: 4, identity: unknown, range: nil, allowsHTML: false))
        let redirected = HTTPURLResponse(url: URL(string: "https://other.fixture.invalid/file")!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
        XCTAssertThrowsError(try DownloadResponseValidation.validate(redirected, bytes: 4, identity: unknown, range: nil, allowsHTML: false))
    }

    private func cookieRecord(generation: UUID, now: Date) -> DownloadRecord {
        var record = DownloadRecord(title: "cookie fixture", quality: "q", format: "bin",
                                    sourceURL: URL(string: "https://fixture.invalid/file")!)
        let cookies = [("session", Optional<Date>.none), ("persistent", now.addingTimeInterval(3600)),
                       ("expired", now.addingTimeInterval(-60))].map { name, expires in
            DownloadCookie(name: name, value: "synthetic-" + name, domain: "fixture.invalid",
                           isSecure: true, isHTTPOnly: true, isHostOnly: true, expires: expires)
        }
        var metadata = DownloadMetadata()
        metadata.requestContext = .init(sourcePageURL: nil, cookies: cookies, credentialGeneration: generation,
                                        cookieAllowedOrigins: ["https://fixture.invalid"])
        record.metadata = metadata
        return record
    }

    func testRecordStoreCookieRoundtripDoesNotExtendSessionOrExpiredCookieLifetime() throws {
        let epoch = UUID(), now = Date(timeIntervalSince1970: 1_000)
        let record = cookieRecord(generation: epoch, now: now)
        let directory = root.appendingPathComponent("CookieRecords")
        let store = DownloadRecordStore(directory: directory)
        XCTAssertTrue(store.saveGeneration(epoch))
        XCTAssertTrue(store.save([record], generation: epoch, now: now))
        let reopened = DownloadRecordStore(directory: directory).load(legacyData: nil, generation: epoch, now: now)
        XCTAssertEqual(reopened.records.first?.metadata?.requestContext?.cookies.map(\.name), ["persistent"])
        XCTAssertEqual(record.metadata?.requestContext?.cookies.map(\.name), ["session", "persistent", "expired"])
        let active = try XCTUnwrap(record.metadata?.requestContext).applying(to: record.sourceURL, generation: epoch, now: now)
        XCTAssertTrue(active.value(forHTTPHeaderField: "Cookie")?.contains("session=") == true)
        XCTAssertFalse(active.value(forHTTPHeaderField: "Cookie")?.contains("expired=") == true)
        let expired = DownloadRecordStore(directory: directory).load(legacyData: nil, generation: epoch, now: now.addingTimeInterval(3601))
        XCTAssertTrue(expired.records.first?.metadata?.requestContext?.cookies.isEmpty == true)
        XCTAssertTrue(store.save([record], generation: epoch, now: now))
        for name in ["downloads.json", "downloads.previous.json"] {
            let snapshot = try JSONDecoder().decode(DownloadRecordStore.Snapshot.self, from: Data(contentsOf: directory.appendingPathComponent(name)))
            XCTAssertEqual(snapshot.records.first?.metadata?.requestContext?.cookies.map(\.name), ["persistent"])
        }
    }

    func testOldPrimaryPreviousAndLegacySnapshotsAllWithdrawSessionCookies() throws {
        let epoch = UUID(), now = Date(timeIntervalSince1970: 1_000)
        let record = cookieRecord(generation: epoch, now: now)
        let raw = try JSONEncoder().encode([record])
        let entries = try JSONSerialization.jsonObject(with: raw)
        let snapshot = try JSONSerialization.data(withJSONObject: ["generation": epoch.uuidString, "records": entries])
        for source in ["primary", "previous", "legacy"] {
            let directory = root.appendingPathComponent(source)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if source == "primary" { try snapshot.write(to: directory.appendingPathComponent("downloads.json")) }
            if source == "previous" {
                try Data("interrupted primary".utf8).write(to: directory.appendingPathComponent("downloads.json"))
                try snapshot.write(to: directory.appendingPathComponent("downloads.previous.json"))
            }
            let store = DownloadRecordStore(directory: directory)
            XCTAssertTrue(store.saveGeneration(epoch))
            let loaded = store.load(legacyData: source == "legacy" ? raw : nil, generation: epoch, now: now)
            XCTAssertEqual(loaded.records.first?.metadata?.requestContext?.cookies.map(\.name), ["persistent"], source)
            XCTAssertTrue(store.save(loaded.records, generation: epoch, now: now), source)
            let backup = directory.appendingPathComponent("downloads.previous.json")
            if FileManager.default.fileExists(atPath: backup.path) {
                let previous = try JSONDecoder().decode(DownloadRecordStore.Snapshot.self, from: Data(contentsOf: backup))
                XCTAssertEqual(previous.records.first?.metadata?.requestContext?.cookies.map(\.name), ["persistent"], source)
            }
        }
    }

    @MainActor
    func testAppStateSuiteSnapshotAndNewInstanceWithdrawSessionCookiesButKeepActiveMemory() throws {
        let suite = "NoxDownloadP1." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = root.appendingPathComponent("AppCookieRecords")
        let state = AppState(defaults: defaults, downloadStoreDirectory: directory)
        let record = cookieRecord(generation: state.downloadCredentialGeneration, now: .now)
        state.downloads = [record]
        XCTAssertTrue(state.persistDownloadsReliably())
        XCTAssertEqual(state.downloads.first?.metadata?.requestContext?.cookies.count, 3)
        let compatibility = try JSONDecoder().decode([DownloadRecord].self, from: XCTUnwrap(defaults.data(forKey: "Nox.downloads")))
        XCTAssertEqual(compatibility.first?.metadata?.requestContext?.cookies.map(\.name), ["persistent"])
        let reopened = AppState(defaults: defaults, downloadStoreDirectory: directory)
        XCTAssertEqual(reopened.downloads.first?.metadata?.requestContext?.cookies.map(\.name), ["persistent"])
        // The old UserDefaults-only migration path must apply the identical filter.
        defaults.set(try JSONEncoder().encode([record]), forKey: "Nox.downloads")
        let legacyDirectory = root.appendingPathComponent("LegacyCookieRecords")
        XCTAssertTrue(DownloadRecordStore(directory: legacyDirectory).saveGeneration(state.downloadCredentialGeneration))
        let migrated = AppState(defaults: defaults, downloadStoreDirectory: legacyDirectory)
        XCTAssertEqual(migrated.downloads.first?.metadata?.requestContext?.cookies.map(\.name), ["persistent"])
        let migratedCompatibility = try JSONDecoder().decode([DownloadRecord].self, from: XCTUnwrap(defaults.data(forKey: "Nox.downloads")))
        XCTAssertEqual(migratedCompatibility.first?.metadata?.requestContext?.cookies.map(\.name), ["persistent"])
    }

    func testMissingCorruptOrConflictingEpochKeepsRecordsAndWithdrawsAllStoredCredentials() throws {
        let epoch = UUID(), now = Date(timeIntervalSince1970: 1_000)
        let record = cookieRecord(generation: epoch, now: now)
        let raw = try JSONEncoder().encode([record])
        for fence in ["missing", "corrupt", "conflicting"] {
            let directory = root.appendingPathComponent("Epoch-" + fence)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let store = DownloadRecordStore(directory: directory)
            if fence == "corrupt" {
                try Data("invalid epoch".utf8).write(to: directory.appendingPathComponent("credential-generation.json"))
            }
            if fence == "conflicting" { XCTAssertTrue(store.saveGeneration(UUID())) }
            let loaded = store.load(legacyData: raw, generation: epoch, now: now)
            XCTAssertEqual(loaded.records.count, 1, fence)
            XCTAssertNotEqual(loaded.generation, epoch, fence)
            XCTAssertTrue(loaded.records.first?.metadata?.requestContext?.cookies.isEmpty == true, fence)
            XCTAssertEqual(loaded.records.first?.metadata?.requestContext?.credentialGeneration, loaded.generation, fence)
        }
    }

    @MainActor
    func testLossyMigrationRetainsGoodRowsQuarantinesBadAndRevokesPersistedCredentials() throws {
        let suite = "NoxDownloadP1." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = root.appendingPathComponent("Records")
        let epoch = UUID()
        defaults.set(epoch.uuidString, forKey: "Nox.downloadCredentialGeneration")
        var good = DownloadRecord(title: "good", quality: "q", format: "bin", sourceURL: URL(string: "https://fixture.invalid/file")!)
        good.status = .downloading; good.cookieHeader = "legacy=must not replay"
        var raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(good)) as! [String: Any]
        raw["metadata"] = ["parserName": "old", "unknownOptionalField": "accepted"]
        var bad = raw; bad["id"] = UUID().uuidString; bad["status"] = "future-state"
        defaults.set(try JSONSerialization.data(withJSONObject: [raw, bad]), forKey: "Nox.downloads")
        let state = AppState(defaults: defaults, downloadStoreDirectory: directory)
        XCTAssertEqual(state.downloads.count, 1)
        XCTAssertEqual(state.downloads[0].status, .queued)
        XCTAssertEqual(state.downloads[0].metadata?.updateDates, [])
        XCTAssertNil(state.downloads[0].cookieHeader)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasPrefix("quarantine-record-") })
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasSuffix(".sealed") })
        XCTAssertTrue(state.revokeDownloadCredentials())
        let evidence = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("quarantine-revoked-backup-") }
        XCTAssertFalse(evidence.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("quarantine.key").path))
        for url in evidence {
            let diagnostic = try String(contentsOf: url, encoding: .utf8)
            XCTAssertTrue(diagnostic.contains("good"))
            XCTAssertFalse(diagnostic.contains("legacy=must not replay"))
        }
        let reopened = AppState(defaults: defaults, downloadStoreDirectory: directory)
        XCTAssertEqual(reopened.downloads.count, 1)
        XCTAssertNotEqual(reopened.downloadCredentialGeneration, epoch)
        XCTAssertTrue(reopened.downloads[0].metadata?.requestContext?.cookies.isEmpty == true)
    }
    @MainActor
    func testStaleEnqueueAndLateSuccessOrErrorCannotAffectNewRun() async throws {
        let suite = "NoxDownloadP1." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(defaults: defaults, downloadStoreDirectory: root.appendingPathComponent("Records"))
        let manager = DownloadManager(store: state, startsAutomatically: false)
        let source = URL(string: "https://fixture.invalid/source")!
        let variant = VideoVariant(quality: "q", format: "bin", url: source)
        let stale = DownloadRequestContext(sourcePageURL: nil, credentialGeneration: manager.credentialGeneration)
        XCTAssertTrue(manager.revokeCredentials())
        XCTAssertFalse(manager.enqueue(title: "stale", variant: variant, referer: nil, requestContext: stale))
        XCTAssertTrue(state.downloads.isEmpty)
        let current = DownloadRequestContext(sourcePageURL: nil, credentialGeneration: manager.credentialGeneration)
        XCTAssertTrue(manager.enqueue(title: "current", variant: variant, referer: nil, requestContext: current))
        let id = try XCTUnwrap(state.downloads.first?.id), token = UUID()
        manager.runTokens[id] = token
        manager.runGuards[id] = DownloadRunGuard(recordID: id, token: token)
        let old = DownloadTaskIdentity(recordID: id, runToken: UUID(), segmentIndex: 0, kind: "http", nonce: UUID())
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let key = DownloadTaskKey(session: session, task: session.downloadTask(with: source))
        let staging = try file("current-stage", Data("new run".utf8))
        let response = HTTPURLResponse(url: source, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
        await manager.completeResponse(key: key, identity: old, stage: staging, response: response)
        manager.failResponse(key: key, identity: old, error: Injected.interruption)
        XCTAssertEqual(manager.runTokens[id], token)
        XCTAssertEqual(state.downloads.first?.status, .queued)
        XCTAssertEqual(try Data(contentsOf: staging), Data("new run".utf8))
        manager.performPause(state.downloads[0])
        XCTAssertNil(manager.runTokens[id])
        XCTAssertEqual(state.downloads[0].status, .paused)
    }

    func testBackgroundCompletionHandlersRunExactlyOnceAfterExplicitDrainSignal() async {
        let identifier = "fixture-" + UUID().uuidString
        let first = expectation(description: "first completion"), second = expectation(description: "second completion")
        first.assertForOverFulfill = true; second.assertForOverFulfill = true
        BackgroundSessionEvents.shared.store(identifier: identifier) { first.fulfill() }
        BackgroundSessionEvents.shared.store(identifier: identifier) { second.fulfill() }
        BackgroundSessionEvents.shared.complete(identifier: identifier)
        BackgroundSessionEvents.shared.complete(identifier: identifier)
        await fulfillment(of: [first, second], timeout: 2)
    }

    func testPendingKeepAliveWaitsWithoutBeingTreatedAsInterruption() {
        XCTAssertTrue(DownloadExecutionPolicy.shouldWait(configured: .pictureInPicture, execution: .init(phase: .starting, mode: .pictureInPicture), isBackground: true))
        XCTAssertTrue(DownloadExecutionPolicy.shouldWait(configured: .continuedProcessing, execution: .init(phase: .submitted, mode: .continuedProcessing), isBackground: true))
        XCTAssertFalse(DownloadExecutionPolicy.isInterruption(configured: .pictureInPicture, execution: .init(phase: .starting, mode: .pictureInPicture), isBackground: true))
        XCTAssertFalse(DownloadExecutionPolicy.isInterruption(configured: .continuedProcessing, execution: .init(phase: .submitted, mode: .continuedProcessing), isBackground: true))
        XCTAssertFalse(DownloadExecutionPolicy.shouldWait(configured: .continuedProcessing, execution: .init(phase: .running, mode: .continuedProcessing), isBackground: true))
        XCTAssertTrue(DownloadExecutionPolicy.isInterruption(configured: .continuedProcessing, execution: .init(phase: .interrupted, mode: .continuedProcessing), isBackground: true))
        XCTAssertFalse(DownloadExecutionPolicy.shouldWait(configured: .off, execution: .init(phase: .idle, mode: .off), isBackground: true))
        XCTAssertFalse(DownloadExecutionPolicy.isInterruption(configured: .off, execution: .init(phase: .idle, mode: .off), isBackground: true))
        XCTAssertFalse(DownloadExecutionPolicy.shouldWait(configured: .pictureInPicture, execution: .init(phase: .idle, mode: .off), isBackground: false))
    }

    @MainActor
    func testRevocationFailureIsVisibleAndOldGenerationStillCannotEnqueue() throws {
        let suite = "NoxDownloadP1." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = root.appendingPathComponent("Records")
        let state = AppState(defaults: defaults, downloadStoreDirectory: directory)
        let manager = DownloadManager(store: state, startsAutomatically: false)
        let old = DownloadRequestContext(sourcePageURL: nil, credentialGeneration: manager.credentialGeneration)
        try FileManager.default.removeItem(at: directory)
        try Data("block directory creation".utf8).write(to: directory)
        XCTAssertFalse(manager.revokeCredentials())
        XCTAssertNotEqual(manager.credentialGeneration, old.credentialGeneration)
        XCTAssertNotNil(state.downloadPersistenceError)
        let variant = VideoVariant(quality: "q", format: "bin", url: URL(string: "https://fixture.invalid/file")!)
        XCTAssertFalse(manager.enqueue(title: "stale", variant: variant, referer: nil, requestContext: old))
        XCTAssertTrue(state.downloads.isEmpty)
    }

}
