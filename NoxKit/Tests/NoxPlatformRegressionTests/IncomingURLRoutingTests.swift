import Combine
import Foundation
import XCTest
import NoxActivity
import NoxCore
@testable import NoxParsing

/// The Xcode platform target compiles the actual three app routing sources.
/// These tests enter through submit(), then use the real confirmation and scan.
@MainActor
final class IncomingURLRoutingTests: XCTestCase {
    private struct PluginFile {
        let url: URL
        let id: String
        let data: Data
    }

    @MainActor
    private final class Fixture {
        let coordinator = PluginImportCoordinator.shared
        let root: URL
        let inbox = DownloadStorage.documentsDirectory.appendingPathComponent("Inbox", isDirectory: true)
        let pendingBefore: Set<URL>
        private var sourceURLs = Set<URL>()
        private var symbolicLinks = Set<URL>()
        private var pluginIDs = Set<String>()
        private var deliveredURLs = Set<URL>()

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            pendingBefore = Set(SharedPluginInbox.pendingPluginURLs())
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            coordinator.updateScenePhase(isActive: false, isBackground: true)
            coordinator.updateScenePhase(isActive: true, isBackground: false)
            XCTAssertNil(coordinator.prompt)
        }

        func makeFile(in directory: URL? = nil) throws -> PluginFile {
            let id = "test.inbox." + UUID().uuidString.lowercased()
            let url = (directory ?? inbox).appendingPathComponent(UUID().uuidString + "-Foo.nxp")
            let data = try pluginData(id: id)
            try data.write(to: url, options: .atomic)
            sourceURLs.insert(url)
            pluginIDs.insert(id)
            return PluginFile(url: url, id: id, data: data)
        }

        func pluginData(id: String, version: String = "1.0") throws -> Data {
            let header = try JSONSerialization.data(withJSONObject: [
                "apiVersion": 1, "id": id, "name": "Inbox routing fixture", "version": version,
                "match": ["hosts": ["allowed.test"]], "permissions": [], "network": []
            ])
            let text = "/* ==NoxPlugin==\n" + String(decoding: header, as: UTF8.self) +
                "\n==NoxPlugin== */\nNox.register({parse:function(){return {variants:[]};}});"
            return try PluginCipher.encrypt(Data(text.utf8))
        }

        func open(_ url: URL) -> IncomingURLCenter {
            let router = IncomingURLCenter(applicationIsActive: { true })
            router.submit(url, source: "platform-regression")
            router.submit(url, source: "duplicate-scene-event")
            XCTAssertNil(coordinator.prompt) // Cold-start files wait for the UI.
            router.markUIReady()
            router.sceneDidBecomeActive()
            return router
        }

        func confirmation() throws -> PluginImportCoordinator.ImportConfirmation {
            let value: PluginImportCoordinator.ImportConfirmation?
            if case .confirmation(let confirmation) = coordinator.prompt { value = confirmation }
            else { value = nil }
            let confirmation = try XCTUnwrap(value)
            deliveredURLs.formUnion(confirmation.items.map(\.url))
            return confirmation
        }

        func assertSupplementaryScansStayQuiet(file: StaticString = #filePath, line: UInt = #line) {
            for _ in 0..<3 {
                coordinator.importPendingInboxPluginsIfNeeded()
                XCTAssertNil(coordinator.prompt, file: file, line: line)
            }
            coordinator.updateScenePhase(isActive: false, isBackground: false) // Alert/Files picker.
            coordinator.updateScenePhase(isActive: true, isBackground: false)
            coordinator.importPendingInboxPluginsIfNeeded()
            XCTAssertNil(coordinator.prompt, file: file, line: line)
        }

        func nextRound() {
            coordinator.updateScenePhase(isActive: false, isBackground: true)
            coordinator.updateScenePhase(isActive: true, isBackground: false)
            coordinator.importPendingInboxPluginsIfNeeded()
        }

        func trackSymbolicLink(_ url: URL) { symbolicLinks.insert(url) }

        func cleanUp() throws {
            if case .confirmation(let value) = coordinator.prompt { coordinator.cancelImport(value) }
            if case .notice(let value) = coordinator.prompt { coordinator.dismissNotice(value) }
            XCTAssertFalse(coordinator.isImporting)
            let managed = Set(SharedPluginInbox.pendingPluginURLs()).subtracting(pendingBefore)
                .union(deliveredURLs.filter { $0.deletingLastPathComponent() != inbox })
            for url in managed {
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
                for name in [".metadata", ".receipts"] {
                    let metadata = url.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
                        .appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".json")
                    if FileManager.default.fileExists(atPath: metadata.path) { try FileManager.default.removeItem(at: metadata) }
                }
            }
            for url in symbolicLinks { try FileManager.default.removeItem(at: url) }
            for url in sourceURLs where FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            for id in pluginIDs {
                let installed = DownloadStorage.pluginsDirectory.appendingPathComponent(id + ".nxp")
                if FileManager.default.fileExists(atPath: installed.path) { try PluginStore.shared.removePlugin(identifier: id) }
            }
            try FileManager.default.removeItem(at: root)
        }
    }

    private func withFixture(_ body: (Fixture) async throws -> Void) async throws {
        let fixture = try Fixture()
        defer {
            do { try fixture.cleanUp() }
            catch { XCTFail("Routing fixture cleanup failed: \(error)") }
        }
        try await body(fixture)
    }

    private func approve(
        _ confirmation: PluginImportCoordinator.ImportConfirmation, fixture: Fixture
    ) async throws -> PluginImportCoordinator.Notice {
        let finished = expectation(description: "Production import completed")
        let observation = fixture.coordinator.$prompt.sink { prompt in
            if case .notice = prompt { finished.fulfill() }
        }
        defer { observation.cancel() }
        fixture.coordinator.confirmImport(confirmation)
        await fulfillment(of: [finished], timeout: 10)
        XCTAssertFalse(fixture.coordinator.isImporting)
        let notice: PluginImportCoordinator.Notice?
        if case .notice(let value) = fixture.coordinator.prompt { notice = value }
        else { notice = nil }
        return try XCTUnwrap(notice)
    }

    func testSystemInboxURLCancellationDefersEverySameRoundScan() async throws {
        try await withFixture { fixture in
            let source = try fixture.makeFile()
            let router = fixture.open(source.url)
            let confirmation = try fixture.confirmation()
            XCTAssertEqual(confirmation.items.map(\.url), [source.url.standardizedFileURL])
            XCTAssertEqual(Set(SharedPluginInbox.pendingPluginURLs()), fixture.pendingBefore)
            fixture.coordinator.cancelImport(confirmation)
            router.sceneDidBecomeActive()
            fixture.assertSupplementaryScansStayQuiet()
            XCTAssertEqual(try Data(contentsOf: source.url), source.data)
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: DownloadStorage.pluginsDirectory.appendingPathComponent(source.id + ".nxp").path
            ))
        }
    }

    func testSystemInboxURLAllowsExplicitRetryAndNextForegroundRound() async throws {
        try await withFixture { fixture in
            let source = try fixture.makeFile()
            _ = fixture.open(source.url)
            fixture.coordinator.cancelImport(try fixture.confirmation())
            fixture.assertSupplementaryScansStayQuiet()
            fixture.coordinator.retryPendingInboxPlugins()
            let explicit = try fixture.confirmation()
            XCTAssertEqual(explicit.items.map(\.url), [source.url.standardizedFileURL])
            fixture.coordinator.cancelImport(explicit)
            fixture.assertSupplementaryScansStayQuiet()
            fixture.nextRound()
            let nextRound = try fixture.confirmation()
            XCTAssertEqual(nextRound.items.map(\.url), [source.url.standardizedFileURL])
            fixture.coordinator.cancelImport(nextRound)
            fixture.assertSupplementaryScansStayQuiet()
            XCTAssertEqual(try Data(contentsOf: source.url), source.data)
        }
    }

    func testSystemInboxURLSuccessRemovesTheScannedOriginal() async throws {
        try await withFixture { fixture in
            let source = try fixture.makeFile()
            _ = fixture.open(source.url)
            let confirmation = try fixture.confirmation()
            XCTAssertEqual(confirmation.items.map(\.url), [source.url.standardizedFileURL])
            let notice = try await approve(confirmation, fixture: fixture)
            let installed = DownloadStorage.pluginsDirectory.appendingPathComponent(source.id + ".nxp")
            XCTAssertEqual(try PluginStore.shared.inspect(from: installed).id, source.id)
            XCTAssertFalse(FileManager.default.fileExists(atPath: source.url.path))
            XCTAssertEqual(Set(SharedPluginInbox.pendingPluginURLs()), fixture.pendingBefore)
            fixture.coordinator.dismissNotice(notice)
            fixture.assertSupplementaryScansStayQuiet()
            fixture.nextRound()
            XCTAssertNil(fixture.coordinator.prompt)
        }
    }

    func testSystemInboxAliasUsesTheAutomaticScannersCanonicalURL() async throws {
        try await withFixture { fixture in
            let source = try fixture.makeFile()
            let alias = fixture.root.appendingPathComponent("InboxAlias", isDirectory: true)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.inbox)
            _ = fixture.open(alias.appendingPathComponent(source.url.lastPathComponent))
            let confirmation = try fixture.confirmation()
            XCTAssertEqual(confirmation.items.map(\.url), [source.url.standardizedFileURL])
            fixture.coordinator.cancelImport(confirmation)
            fixture.assertSupplementaryScansStayQuiet()
            XCTAssertEqual(try Data(contentsOf: source.url), source.data)
        }
    }

    func testFailedSystemInboxInstallRetainsBytesAndExplicitRetry() async throws {
        try await withFixture { fixture in
            let source = try fixture.makeFile()
            _ = fixture.open(source.url)
            let confirmation = try fixture.confirmation()
            let changed = try fixture.pluginData(id: source.id, version: "2.0")
            try changed.write(to: source.url, options: .atomic)
            let notice = try await approve(confirmation, fixture: fixture)
            XCTAssertEqual(try Data(contentsOf: source.url), changed)
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: DownloadStorage.pluginsDirectory.appendingPathComponent(source.id + ".nxp").path
            ))
            fixture.coordinator.dismissNotice(notice)
            fixture.assertSupplementaryScansStayQuiet()
            fixture.coordinator.retryPendingInboxPlugins()
            let retry = try fixture.confirmation()
            XCTAssertEqual(retry.items.first?.inspection.version, "2.0")
            fixture.coordinator.cancelImport(retry)
        }
    }

    func testExternalURLCancellationAndSuccessNeverRemoveTheSource() async throws {
        try await withFixture { fixture in
            let source = try fixture.makeFile(in: fixture.root)
            _ = fixture.open(source.url)
            let confirmation = try fixture.confirmation()
            let staged = try XCTUnwrap(confirmation.items.first?.url)
            XCTAssertNotEqual(staged, source.url)
            XCTAssertTrue(SharedPluginInbox.contains(staged))
            fixture.coordinator.cancelImport(confirmation)
            fixture.assertSupplementaryScansStayQuiet()
            XCTAssertEqual(try Data(contentsOf: source.url), source.data)
            XCTAssertEqual(try Data(contentsOf: staged), source.data)
            fixture.coordinator.retryPendingInboxPlugins()
            let retry = try fixture.confirmation()
            XCTAssertEqual(retry.items.map(\.url), [staged])
            let notice = try await approve(retry, fixture: fixture)
            XCTAssertTrue(PluginTransferStore(directoryURL: staged.deletingLastPathComponent())
                .isAcknowledged(staged, matching: source.data))
            XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
            XCTAssertEqual(try Data(contentsOf: source.url), source.data)
            fixture.coordinator.dismissNotice(notice)
            fixture.assertSupplementaryScansStayQuiet()
            fixture.nextRound()
            XCTAssertNil(fixture.coordinator.prompt)
        }
    }

    func testSystemInboxSymlinkCannotTurnAnExternalSourceIntoCleanupOwnedBytes() async throws {
        try await withFixture { fixture in
            let external = try fixture.makeFile(in: fixture.root)
            let link = fixture.inbox.appendingPathComponent(UUID().uuidString + ".nxp")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external.url)
            fixture.trackSymbolicLink(link)
            _ = fixture.open(link)
            let confirmation = try fixture.confirmation()
            let staged = try XCTUnwrap(confirmation.items.first?.url)
            XCTAssertTrue(SharedPluginInbox.contains(staged))
            XCTAssertNotEqual(staged, link)
            let notice = try await approve(confirmation, fixture: fixture)
            XCTAssertEqual(try Data(contentsOf: external.url), external.data)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), external.url.path)
            fixture.coordinator.dismissNotice(notice)
        }
    }
}
