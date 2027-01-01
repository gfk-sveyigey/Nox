import Foundation
import XCTest
@testable import NoxParsing

@MainActor
final class PluginImportReviewTests: XCTestCase {
    private func isolated(_ body: (PluginStore, URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "NoxBrowserRegressionTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        try body(PluginStore(directory: directory.appendingPathComponent("installed"), defaults: defaults), directory)
    }

    func testNewPluginRequiresApprovalAndCancellationPreservesSource() throws {
        try isolated { store, directory in
            let source = directory.appendingPathComponent("new.nxp")
            try syntheticPluginData().write(to: source)
            let inspection = try store.inspect(from: source)
            XCTAssertFalse(inspection.exists)
            let review = PluginImportReview(items: [.init(url: source, sourceName: "Synthetic source", inspection: inspection)], store: store)
            XCTAssertTrue(store.loadParsers().isEmpty)
            review.cancel()
            XCTAssertTrue(review.installAfterConfirmation().isEmpty)
            XCTAssertTrue(store.loadParsers().isEmpty)
            XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        }
    }

    func testBatchOnlyInstallsApprovedUnchangedBytesAndRetainsFailure() throws {
        try isolated { store, directory in
            let first = directory.appendingPathComponent("first.nxp")
            let second = directory.appendingPathComponent("second.nxp")
            try syntheticPluginData(id: "test.first").write(to: first)
            try syntheticPluginData(id: "test.second").write(to: second)
            let review = PluginImportReview(items: [
                .init(url: first, sourceName: "First", inspection: try store.inspect(from: first)),
                .init(url: second, sourceName: "Second", inspection: try store.inspect(from: second))
            ], store: store)
            try syntheticPluginData(id: "test.second", version: "2.0", permissions: ["cookies"]).write(to: second)
            let results = review.installAfterConfirmation()
            XCTAssertEqual(results.count, 2)
            _ = try results[0].result.get()
            XCTAssertThrowsError(try results[1].result.get())
            XCTAssertEqual(store.loadParsers().map(\.identifier), ["test.first"])
            XCTAssertTrue(review.installAfterConfirmation().isEmpty)
            XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        }
    }

    func testUpdateDisclosesChangedPermissionsBeforeAnyWrite() throws {
        try isolated { store, directory in
            let source = directory.appendingPathComponent("update.nxp")
            try syntheticPluginData().write(to: source)
            let initial = try store.inspect(from: source)
            let first = PluginImportReview(items: [.init(url: source, sourceName: "Synthetic", inspection: initial)], store: store)
            _ = try XCTUnwrap(first.installAfterConfirmation().first).result.get()
            try syntheticPluginData(version: "2.0", permissions: ["cookies", "http", "page.eval"]).write(to: source)
            let update = try store.inspect(from: source)
            XCTAssertTrue(update.exists)
            XCTAssertEqual(update.previousPermissions, [])
            XCTAssertEqual(Set(update.permissions), ["cookies", "http", "page.eval"])
            let review = PluginImportReview(items: [.init(url: source, sourceName: "Synthetic", inspection: update)], store: store)
            review.cancel()
            XCTAssertEqual(try store.inspect(from: source).existingVersion, "1.0")
        }
    }
}
