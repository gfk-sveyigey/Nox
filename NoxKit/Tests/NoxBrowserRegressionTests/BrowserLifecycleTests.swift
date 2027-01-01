import Combine
import Foundation
import WebKit
import XCTest
import NoxCore
@testable import NoxParsing
@testable import NoxBrowser

@MainActor
private final class SiteFlags: SiteAvailabilityProviding {
    var enabled = true
    var siteAvailabilityRevision = 0
    func isSiteEnabled(_ identifier: String) -> Bool { enabled }
}

@MainActor
private final class ControlledParser: VideoSiteParser {
    let identifier: String
    let displayName = "Controlled"
    let pluginVersion: String?
    let entered = TestGate<Void>()
    let finish = TestGate<Void>()
    let slowFirst: Bool
    var calls = 0
    init(identifier: String = "test.controlled", version: String = "1", slowFirst: Bool = false) {
        self.identifier = identifier
        self.pluginVersion = version
        self.slowFirst = slowFirst
    }
    func canHandle(_ url: URL) -> Bool { url.host == "allowed.test" }
    func claimsHost(_ url: URL) -> Bool { canHandle(url) }
    func parse(page: WebPageContext) async throws -> [VideoVariant] {
        calls += 1
        if slowFirst && calls == 1 {
            entered.open(())
            await finish.wait() // Deliberately ignores cancellation to exercise the consumer.
        }
        return [VideoVariant(quality: pluginVersion!, format: "mp4", url: URL(string: "https://allowed.test/file.mp4")!)]
    }
}

@MainActor
final class BrowserLifecycleTests: XCTestCase {
    private func waitForPrerequisite(_ expectation: XCTestExpectation) async -> Bool {
        let result = await XCTWaiter.fulfillment(of: [expectation], timeout: 5)
        XCTAssertEqual(result, .completed, "Prerequisite not met: \(expectation.expectationDescription)")
        return result == .completed
    }

    private func load(_ parser: VideoParser, _ path: String) async -> Bool {
        let ready = expectation(description: "synthetic document ready: \(path)")
        var observation: AnyCancellable?
        defer { observation?.cancel() }
        observation = parser.$pageReady.dropFirst().filter { $0 }.prefix(1).sink { _ in ready.fulfill() }
        parser.browserWebView.loadSimulatedRequest(URLRequest(url: URL(string: "https://allowed.test/" + path)!),
                                                   responseHTML: "<html><title>Synthetic</title><body>Fixture</body></html>")
        guard await waitForPrerequisite(ready) else { return false }
        observation?.cancel()
        observation = nil
        _ = await parser.rescanPage()
        _ = await parser.rescanPage()
        return true
    }

    private func waitForEntry(_ gate: TestGate<Void>) async -> Bool {
        defer { gate.onOpen = nil }
        if gate.isOpen { return true }
        let entered = expectation(description: "controlled asynchronous operation entered")
        gate.onOpen = { entered.fulfill() }
        return await waitForPrerequisite(entered)
    }

    private func cleanUp(_ parser: VideoParser, controlled: ControlledParser) {
        parser.suspendDocument()
        controlled.entered.onOpen = nil
        controlled.finish.onOpen = nil
        controlled.finish.open(())
    }

    func testSlowAThenBThenADoesNotPopulateReturnedACache() async throws {
        let controlled = ControlledParser(slowFirst: true)
        let registry = VideoSiteParserRegistry(parsers: [controlled])
        let parser = VideoParser(sites: SiteFlags(), registry: registry, websiteDataStore: .nonPersistent())
        defer { cleanUp(parser, controlled: controlled) }
        guard await load(parser, "a") else { return }
        let firstGeneration = parser.documentID
        let first = Task { @MainActor in try await parser.parseCurrentPage() }
        defer { first.cancel() }
        guard await waitForEntry(controlled.entered) else { return }
        guard await load(parser, "b") else { return }
        guard await load(parser, "a") else { return }
        controlled.finish.open(())
        do { _ = try await first.value; XCTFail("Old A must be cancelled") } catch { }
        let fresh = try await parser.parseCurrentPage()
        XCTAssertNotEqual(fresh.sourceDocumentID, firstGeneration)
        XCTAssertEqual(fresh.sourceDocumentID, parser.documentID)
        XCTAssertEqual(controlled.calls, 2)
        _ = try await parser.parseCurrentPage()
        XCTAssertEqual(controlled.calls, 2, "Only the current generation may be cached")
    }

    func testSameIDPluginUpdateCancelsOldTaskAndInvalidatesCache() async throws {
        let old = ControlledParser(slowFirst: true)
        let registry = VideoSiteParserRegistry(parsers: [old])
        let parser = VideoParser(sites: SiteFlags(), registry: registry, websiteDataStore: .nonPersistent())
        defer { cleanUp(parser, controlled: old) }
        guard await load(parser, "watch") else { return }
        let pending = Task { @MainActor in try await parser.parseCurrentPage() }
        defer { pending.cancel() }
        guard await waitForEntry(old.entered) else { return }
        let updated = ControlledParser(version: "2")
        registry.setParsers([updated])
        parser.refreshSiteRules()
        old.finish.open(())
        do { _ = try await pending.value; XCTFail("The replaced plugin must not publish") } catch { }
        _ = await parser.rescanPage()
        let result = try await parser.parseCurrentPage()
        XCTAssertEqual(result.variants.first?.quality, "2")
    }

    func testRegistryMoveChangesWinnerAndCancelsOutstandingOldOrder() async throws {
        let first = ControlledParser(identifier: "test.first", slowFirst: true)
        let second = ControlledParser(identifier: "test.second", version: "second")
        let registry = VideoSiteParserRegistry(parsers: [first, second])
        let parser = VideoParser(sites: SiteFlags(), registry: registry, websiteDataStore: .nonPersistent())
        defer { cleanUp(parser, controlled: first) }
        guard await load(parser, "watch") else { return }
        let pending = Task { @MainActor in try await parser.parseCurrentPage() }
        defer { pending.cancel() }
        guard await waitForEntry(first.entered) else { return }
        registry.move(fromOffsets: IndexSet(integer: 1), toOffset: 0)
        parser.refreshSiteRules()
        first.finish.open(())
        do { _ = try await pending.value; XCTFail("The old priority order must not publish") } catch { }
        _ = await parser.rescanPage()
        let result = try await parser.parseCurrentPage()
        XCTAssertEqual(result.variants.first?.quality, "second")
    }

    func testDisabledParserAndHomeInvalidateOutstandingResults() async throws {
        let controlled = ControlledParser(slowFirst: true)
        let flags = SiteFlags()
        let registry = VideoSiteParserRegistry(parsers: [controlled])
        let parser = VideoParser(sites: flags, registry: registry, websiteDataStore: .nonPersistent())
        defer { cleanUp(parser, controlled: controlled) }
        guard await load(parser, "watch") else { return }
        let generation = parser.documentID
        let pending = Task { @MainActor in try await parser.parseCurrentPage() }
        defer { pending.cancel() }
        guard await waitForEntry(controlled.entered) else { return }
        flags.enabled = false
        flags.siteAvailabilityRevision += 1
        XCTAssertFalse(parser.isCurrentDocument(generation), "Disable is effective before a SwiftUI onChange callback")
        parser.refreshSiteRules()
        parser.suspendDocument()
        controlled.finish.open(())
        do { _ = try await pending.value; XCTFail("Home must reject a late result") } catch { }
        XCTAssertFalse(parser.canParseCurrentPage)
        XCTAssertFalse(parser.isCurrentDocument(generation))
    }

    func testSPAAToBToAInvalidatesLiveContextBeforeQueuedBridgeDelivery() async throws {
        let controlled = ControlledParser()
        let parser = VideoParser(sites: SiteFlags(), registry: VideoSiteParserRegistry(parsers: [controlled]),
                                 websiteDataStore: .nonPersistent())
        defer { cleanUp(parser, controlled: controlled) }
        guard await load(parser, "a") else { return }
        let generation = parser.documentID
        _ = try await parser.browserWebView.evaluateJavaScript("history.pushState({}, '', '/b'); history.pushState({}, '', '/a');")
        do {
            try await parser.validateDocument(generation)
            XCTFail("Returning to the same URL cannot revive the original route")
        } catch { }
        XCTAssertFalse(parser.isCurrentDocument(generation))
    }
}
