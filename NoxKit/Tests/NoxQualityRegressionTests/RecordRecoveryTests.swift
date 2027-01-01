import Foundation
import XCTest
import NoxCore

final class RecordRecoveryTests: XCTestCase {
    private func sandbox() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("NoxQuality-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func entry(id: UUID = UUID(), status: String = "paused", received: Int = 0) -> [String: Any] {
        ["id": id.uuidString, "title": "Synthetic record", "quality": "fixture", "format": "mp4",
         "sourceURL": "https://media.example/video.mp4", "status": status, "progress": 0.25,
         "createdAt": 0, "receivedBytes": received, "metadata": ["parserName": "old-fixture"]]
    }

    func testOneUnknownStatusDoesNotEraseValidRecordsOrRecoveryEvidence() throws {
        let root = try sandbox()
        let id = UUID()
        let badID = UUID()
        var bad = entry(id: badID, status: "future-invalid-status")
        bad["cookieHeader"] = "SyntheticCredentialMustNotPersist"
        let raw = try JSONSerialization.data(withJSONObject: [entry(id: id), bad])
        let store = DownloadRecordStore(directory: root)
        let generation = UUID()
        XCTAssertTrue(store.saveGeneration(generation))
        let recovered = store.load(legacyData: raw, generation: generation)
        XCTAssertEqual(recovered.records.map(\.id), [id])
        XCTAssertEqual(recovered.records.first?.metadata?.parserName, "old-fixture")
        let quarantine = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("quarantine-") }
        let diagnostics = quarantine.filter { $0.lastPathComponent.hasPrefix("quarantine-record-") && $0.pathExtension == "json" }
        let sealed = quarantine.filter { $0.lastPathComponent.hasPrefix("quarantine-raw-") && $0.pathExtension == "sealed" }
        XCTAssertFalse(diagnostics.isEmpty)
        XCTAssertFalse(sealed.isEmpty)
        XCTAssertEqual(quarantine.count, diagnostics.count + sealed.count, "Unknown quarantine evidence type")
        let marker = Data("SyntheticCredentialMustNotPersist".utf8)
        for file in diagnostics {
            let data = try Data(contentsOf: file)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(object["id"] as? String, badID.uuidString)
            XCTAssertEqual(object["status"] as? String, "future-invalid-status")
            XCTAssertEqual(object["cookieHeader"] as? String, "[redacted]")
            XCTAssertNil(data.range(of: marker))
        }
        for file in sealed {
            let data = try Data(contentsOf: file)
            XCTAssertFalse(data.isEmpty)
            XCTAssertNotEqual(data, raw)
            XCTAssertNil(data.range(of: marker), "Raw evidence must not expose the synthetic plaintext credential")
        }
        // Match AppState: fence first, then snapshot, then a caller restored from the same persisted epoch.
        XCTAssertTrue(store.saveGeneration(recovered.generation))
        XCTAssertTrue(store.save(recovered.records, generation: recovered.generation))
        let restarted = DownloadRecordStore(directory: root).load(legacyData: nil, generation: generation)
        XCTAssertEqual(restarted.records.map(\.id), [id])
        XCTAssertEqual(restarted.generation, generation)
    }

    func testLegacyCancelledAndInterruptedStatesMigrateIndependently() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            entry(status: "cancelled", received: 32), entry(status: "cancelled"),
            entry(status: "downloading", received: 32), entry(status: "finished", received: 32)
        ])
        let recovered = DownloadRecordStore(directory: try sandbox()).load(legacyData: data, generation: UUID())
        XCTAssertEqual(recovered.records.map(\.status), [.paused, .notStarted, .queued, .finished])
        XCTAssertEqual(recovered.records.map { $0.receivedBytes ?? 0 }, [32, 0, 32, 32])
    }

    func testCorruptPrimaryFallsBackToPreviousSnapshot() throws {
        let root = try sandbox()
        let first = DownloadRecord(title: "one", quality: "fixture", format: "mp4", sourceURL: URL(string: "https://media.example/1")!)
        let second = DownloadRecord(title: "two", quality: "fixture", format: "mp4", sourceURL: URL(string: "https://media.example/2")!)
        let generation = UUID()
        let store = DownloadRecordStore(directory: root)
        XCTAssertTrue(store.saveGeneration(generation))
        XCTAssertTrue(store.save([first], generation: generation))
        XCTAssertTrue(store.save([first, second], generation: generation))
        try Data("{truncated".utf8).write(to: root.appendingPathComponent("downloads.json"))
        let recovered = DownloadRecordStore(directory: root).load(legacyData: nil, generation: generation)
        XCTAssertEqual(recovered.records.map(\.id), [first.id])
        XCTAssertEqual(recovered.generation, generation)
    }

    func testLegacyRawCredentialsAreRemovedDuringRecordMigration() throws {
        var old = entry()
        old["cookieHeader"] = "legacy=synthetic"
        old["metadata"] = ["requestHeaders": ["Authorization": "Synthetic fixture", "User-Agent": "NoxQualityFixture"]]
        let raw = try JSONSerialization.data(withJSONObject: [old])
        let generation = UUID()
        let recovered = DownloadRecordStore(directory: try sandbox()).load(legacyData: raw, generation: generation)
        let record = try XCTUnwrap(recovered.records.first)
        XCTAssertNil(record.cookieHeader)
        XCTAssertNil(record.metadata?.requestHeaders)
        let context = try XCTUnwrap(record.metadata?.requestContext)
        XCTAssertNotEqual(recovered.generation, generation, "Legacy data without a persisted fence cannot authorize an old epoch")
        let request = try context.applying(to: URL(string: "https://media.example/video")!, generation: recovered.generation)
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    private func authenticatedRecord(generation: UUID, now: Date) -> DownloadRecord {
        var metadata = DownloadMetadata()
        metadata.requestContext = DownloadRequestContext(sourcePageURL: nil, headers: [
            DownloadScopedHeader(name: "Authorization", value: "SyntheticScopedAuthorization", allowedOrigins: ["https://media.example:443"])
        ], cookies: [
            DownloadCookie(name: "session", value: "SyntheticSession", domain: "media.example", isSecure: true, isHTTPOnly: true, isHostOnly: true),
            DownloadCookie(name: "expired", value: "SyntheticExpired", domain: "media.example", isSecure: true, isHTTPOnly: true, isHostOnly: true, expires: now.addingTimeInterval(-1)),
            DownloadCookie(name: "persistent", value: "SyntheticPersistent", domain: "media.example", isSecure: true, isHTTPOnly: true, isHostOnly: true, expires: now.addingTimeInterval(3600))
        ], credentialGeneration: generation, cookieAllowedOrigins: ["https://media.example:443"])
        return DownloadRecord(title: "Synthetic authenticated record", quality: "fixture", format: "mp4",
                              sourceURL: URL(string: "https://media.example/video")!, metadata: metadata)
    }

    func testMissingCorruptAndConflictingEpochsPreserveRecordsWithoutRestoringCredentials() throws {
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        for failure in ["missing", "corrupt", "conflicting"] {
            let root = try sandbox()
            let store = DownloadRecordStore(directory: root)
            let saved = UUID()
            let otherCaller = UUID()
            let original = authenticatedRecord(generation: saved, now: now)
            XCTAssertTrue(store.saveGeneration(saved))
            XCTAssertTrue(store.save([original], generation: saved, now: now))
            let fence = root.appendingPathComponent("credential-generation.json")
            if failure == "missing" { try FileManager.default.removeItem(at: fence) }
            if failure == "corrupt" { try Data("{broken-epoch".utf8).write(to: fence) }
            let caller = failure == "conflicting" ? otherCaller : saved
            let recovered = DownloadRecordStore(directory: root).load(legacyData: nil, generation: caller, now: now)
            XCTAssertEqual(recovered.records.map(\.id), [original.id], failure)
            XCTAssertNotEqual(recovered.generation, saved, failure)
            XCTAssertNotEqual(recovered.generation, otherCaller, failure)
            let context = try XCTUnwrap(recovered.records.first?.metadata?.requestContext)
            let request = try context.applying(to: original.sourceURL, generation: recovered.generation, now: now)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), failure)
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"), failure)
            XCTAssertThrowsError(try original.metadata?.requestContext?.applying(to: original.sourceURL, generation: recovered.generation, now: now))
        }
    }

    func testPreviousSnapshotCannotRestoreAuthenticationAcrossEpochRevocation() throws {
        let root = try sandbox()
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        let old = UUID()
        let current = UUID()
        let original = authenticatedRecord(generation: old, now: now)
        let store = DownloadRecordStore(directory: root)
        XCTAssertTrue(store.saveGeneration(old))
        XCTAssertTrue(store.save([original], generation: old, now: now))
        XCTAssertTrue(store.save([original], generation: old, now: now))
        // Revoke the fence, then interrupt before the primary snapshot can be replaced.
        XCTAssertTrue(store.saveGeneration(current))
        try Data("{truncated".utf8).write(to: root.appendingPathComponent("downloads.json"))
        let recovered = DownloadRecordStore(directory: root).load(legacyData: nil, generation: current, now: now)
        XCTAssertEqual(recovered.generation, current)
        XCTAssertEqual(recovered.records.map(\.id), [original.id])
        let context = try XCTUnwrap(recovered.records.first?.metadata?.requestContext)
        let request = try context.applying(to: original.sourceURL, generation: current, now: now)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
    }

    func testSaveSanitizesSessionAndExpiredCookiesWithoutMutatingActiveContext() throws {
        let root = try sandbox()
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        let generation = UUID()
        let original = authenticatedRecord(generation: generation, now: now)
        let context = try XCTUnwrap(original.metadata?.requestContext)
        let active = try context.applying(to: original.sourceURL, generation: generation, now: now)
        XCTAssertEqual(Set(try XCTUnwrap(active.value(forHTTPHeaderField: "Cookie")).components(separatedBy: "; ")),
                       Set(["session=SyntheticSession", "persistent=SyntheticPersistent"]))
        let store = DownloadRecordStore(directory: root)
        XCTAssertTrue(store.saveGeneration(generation))
        XCTAssertTrue(store.save([original], generation: generation, now: now))
        let data = try Data(contentsOf: root.appendingPathComponent("downloads.json"))
        let snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rawRecords = try XCTUnwrap(snapshot["records"] as? [Any])
        let persisted = try JSONDecoder().decode([DownloadRecord].self, from: JSONSerialization.data(withJSONObject: rawRecords))
        XCTAssertEqual(persisted.first?.metadata?.requestContext?.cookies.map(\.name), ["persistent"])
        XCTAssertEqual(original.metadata?.requestContext?.cookies.map(\.name), ["session", "expired", "persistent"])
        let restarted = DownloadRecordStore(directory: root).load(legacyData: nil, generation: generation, now: now)
        XCTAssertEqual(restarted.generation, generation)
        XCTAssertEqual(restarted.records.first?.metadata?.requestContext?.cookies.map(\.name), ["persistent"])
    }

    func testPrimaryPreviousAndLegacyLoadFilterHistoricalSessionCookies() throws {
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        let generation = UUID()
        let original = authenticatedRecord(generation: generation, now: now)
        let legacy = try JSONEncoder().encode([original])
        let objects = try JSONSerialization.jsonObject(with: legacy)
        let snapshotObject: [String: Any] = ["schema": 1, "generation": generation.uuidString, "records": objects]
        let snapshot = try JSONSerialization.data(withJSONObject: snapshotObject)
        for source in ["primary", "previous", "legacy"] {
            let root = try sandbox()
            let store = DownloadRecordStore(directory: root)
            XCTAssertTrue(store.saveGeneration(generation))
            if source == "primary" { try snapshot.write(to: root.appendingPathComponent("downloads.json")) }
            if source == "previous" {
                try Data("{truncated".utf8).write(to: root.appendingPathComponent("downloads.json"))
                try snapshot.write(to: root.appendingPathComponent("downloads.previous.json"))
            }
            let recovered = DownloadRecordStore(directory: root).load(legacyData: source == "legacy" ? legacy : nil,
                                                                      generation: generation, now: now)
            XCTAssertEqual(recovered.generation, generation, source)
            XCTAssertEqual(recovered.records.map(\.id), [original.id], source)
            let context = try XCTUnwrap(recovered.records.first?.metadata?.requestContext)
            XCTAssertEqual(context.cookies.map(\.name), ["persistent"], source)
            let request = try context.applying(to: original.sourceURL, generation: generation, now: now)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "persistent=SyntheticPersistent", source)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "SyntheticScopedAuthorization", source)
        }
    }
}
