import Foundation
import XCTest
import NoxCore
import NoxParsing
import NoxState

final class StateAndCaptureIntegrationTests: XCTestCase {
    @MainActor
    func testRevocationPersistsNewGenerationAndRemovesAuthenticationOnReload() async throws {
        let suite = "NoxQuality-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let state = AppState(defaults: defaults, downloadStoreDirectory: directory)
        let old = state.downloadCredentialGeneration
        var metadata = DownloadMetadata()
        metadata.requestContext = DownloadRequestContext(sourcePageURL: nil, headers: [
            DownloadScopedHeader(name: "Authorization", value: "SyntheticAuthorizationMustBeRevoked", allowedOrigins: ["https://media.example:443"])
        ], cookies: [DownloadCookie(name: "fixture", value: "SyntheticCookieMustBeRevoked", domain: "media.example",
                                   isSecure: true, isHTTPOnly: true, isHostOnly: true)],
           credentialGeneration: old, cookieAllowedOrigins: ["https://media.example:443"])
        let record = DownloadRecord(title: "Synthetic", quality: "fixture", format: "mp4",
                                    sourceURL: URL(string: "https://media.example/video")!, metadata: metadata)
        state.addDownload(record)
        XCTAssertTrue(state.persistDownloadsReliably())
        XCTAssertTrue(state.revokeDownloadCredentials())
        let next = state.downloadCredentialGeneration
        XCTAssertNotEqual(next, old)
        let restarted = AppState(defaults: defaults, downloadStoreDirectory: directory)
        XCTAssertEqual(restarted.downloadCredentialGeneration, next)
        let context = try XCTUnwrap(restarted.downloads.first?.metadata?.requestContext)
        let request = try context.applying(to: record.sourceURL, generation: next)
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertThrowsError(try metadata.requestContext?.applying(to: record.sourceURL, generation: next))
        let persisted = try XCTUnwrap(defaults.data(forKey: "Nox.downloads"))
        let text = String(decoding: persisted, as: UTF8.self)
        XCTAssertFalse(text.contains("SyntheticAuthorizationMustBeRevoked"))
        XCTAssertFalse(text.contains("SyntheticCookieMustBeRevoked"))
    }

    @MainActor
    func testFailedIsolatedRecordWriteDoesNotReplaceLegacyDefaultsWithEmptyRecords() async throws {
        let suite = "NoxQuality-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let blockingFile = root.appendingPathComponent("not-a-directory")
        try Data([0]).write(to: blockingFile)
        let old = DownloadRecord(title: "Preserve", quality: "fixture", format: "mp4", sourceURL: URL(string: "https://media.example/video")!)
        let legacy = try JSONEncoder().encode([old])
        defaults.set(legacy, forKey: "Nox.downloads")
        let state = AppState(defaults: defaults, downloadStoreDirectory: blockingFile)
        XCTAssertFalse(state.persistDownloadsReliably())
        XCTAssertNotNil(state.downloadPersistenceError)
        XCTAssertEqual(defaults.data(forKey: "Nox.downloads"), legacy)
    }

    @MainActor
    func testAwaitedCredentialCaptureCannotSurvivePageChangeAndOverlappingClear() async throws {
        let page = PageOperationIdentity()
        let fence = CredentialCaptureFence()
        let document = page.generation
        let token = try XCTUnwrap(fence.captureToken())
        await Task.yield()
        let first = fence.beginClearing()
        let second = fence.beginClearing()
        page.invalidate()
        fence.endClearing(first)
        XCTAssertNil(fence.captureToken())
        XCTAssertFalse(fence.isValid(token))
        XCTAssertThrowsError(try page.check(document))
        fence.endClearing(second)
        let replacement = try XCTUnwrap(fence.captureToken())
        XCTAssertNotEqual(replacement, token)
        XCTAssertTrue(fence.isValid(replacement))
        XCTAssertFalse(fence.isValid(token))
    }

    func testBrowserAndDownloadShareExplicitOriginPortContract() {
        let same = URL(string: "https://MEDIA.example:443/video")!
        XCTAssertEqual(BrowserOrigin.value(same), "https://media.example:443")
        XCTAssertEqual(DownloadRequestContext.origin(of: same), "https://media.example:443")
        XCTAssertFalse(BrowserOrigin.isSame(same, URL(string: "https://media.example:444/video")!))
        XCTAssertNil(BrowserOrigin.value(URL(string: "https://fixture:fixture@media.example/video")!))
    }

    @MainActor
    func testPersistAndNewStateStripSessionCookiesWithoutChangingRunningState() async throws {
        let suite = "NoxQuality-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let state = AppState(defaults: defaults, downloadStoreDirectory: directory)
        let generation = state.downloadCredentialGeneration
        let now = Date()
        var metadata = DownloadMetadata()
        metadata.requestContext = DownloadRequestContext(sourcePageURL: nil, cookies: [
            DownloadCookie(name: "session", value: "SyntheticSession", domain: "media.example", isSecure: true, isHTTPOnly: true, isHostOnly: true),
            DownloadCookie(name: "expired", value: "SyntheticExpired", domain: "media.example", isSecure: true, isHTTPOnly: true, isHostOnly: true, expires: now.addingTimeInterval(-60)),
            DownloadCookie(name: "persistent", value: "SyntheticPersistent", domain: "media.example", isSecure: true, isHTTPOnly: true, isHostOnly: true, expires: now.addingTimeInterval(3600))
        ], credentialGeneration: generation, cookieAllowedOrigins: ["https://media.example:443"])
        let record = DownloadRecord(title: "Cookie persistence", quality: "fixture", format: "mp4",
                                    sourceURL: URL(string: "https://media.example/video")!, metadata: metadata)
        state.addDownload(record)
        XCTAssertTrue(state.persistDownloadsReliably())
        XCTAssertEqual(state.downloads.first?.metadata?.requestContext?.cookies.map(\.name), ["session", "expired", "persistent"])
        let legacyData = try XCTUnwrap(defaults.data(forKey: "Nox.downloads"))
        let legacy = try JSONDecoder().decode([DownloadRecord].self, from: legacyData)
        XCTAssertEqual(legacy.first?.metadata?.requestContext?.cookies.map(\.name), ["persistent"])
        let diskData = try Data(contentsOf: directory.appendingPathComponent("downloads.json"))
        let disk = try XCTUnwrap(JSONSerialization.jsonObject(with: diskData) as? [String: Any])
        let rawRecords = try XCTUnwrap(disk["records"] as? [Any])
        let persisted = try JSONDecoder().decode([DownloadRecord].self, from: JSONSerialization.data(withJSONObject: rawRecords))
        XCTAssertEqual(persisted.first?.metadata?.requestContext?.cookies.map(\.name), ["persistent"])
        let restarted = AppState(defaults: defaults, downloadStoreDirectory: directory)
        XCTAssertEqual(restarted.downloadCredentialGeneration, generation)
        XCTAssertEqual(restarted.downloads.map(\.id), [record.id])
        let restored = try XCTUnwrap(restarted.downloads.first?.metadata?.requestContext)
        XCTAssertEqual(restored.cookies.map(\.name), ["persistent"])
        let request = try restored.applying(to: record.sourceURL, generation: generation)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "persistent=SyntheticPersistent")
        XCTAssertEqual(state.downloads.first?.metadata?.requestContext?.cookies.map(\.name), ["session", "expired", "persistent"])
    }
}
