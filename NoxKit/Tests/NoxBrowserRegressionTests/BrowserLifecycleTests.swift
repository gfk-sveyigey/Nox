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
private final class LifecycleTrace {
    // Separate budgets keep state notifications from hiding await/cleanup boundaries.
    private let identity: String
    // XCTest-only opt-in; the native test target does not define DEBUG.
    private let parserIdentity = UUID().uuidString
    private var parserDiagnosticCount = 0
    private let started: TimeInterval
    private let anchorWall: TimeInterval
    private let anchorUptimeAfter: TimeInterval
    private weak var parser: VideoParser?
    private var subscriptions: [AnyCancellable] = []
    private var phaseCount = 0
    private var observationCount = 0
    private var droppedPhases = 0
    private var droppedObservations = 0
    private var sequence = 0
    private var loadNumber = 0
    private var fixture = "none"
    private var navigationID = "none"
    private var lastPhase = "case.begin"
    private var finished = false
    private var externalBudgetReported = false

    init(_ method: String) {
        identity = "NoxBrowserRegressionTests/BrowserLifecycleTests/" + String(method.prefix(128))
        started = ProcessInfo.processInfo.systemUptime
        anchorWall = Date().timeIntervalSince1970
        anchorUptimeAfter = ProcessInfo.processInfo.systemUptime
        mark("case.begin")
    }

    func attach(_ parser: VideoParser) {
        self.parser = parser
        parser.setLifecycleDiagnosticSink { [weak self] event in
            self?.parserDiagnostic(event)
        }
        // Published values are willSet observations, not navigation delegate callbacks.
        subscriptions = [
            parser.$pageReady.dropFirst().sink { [weak self] value in
                self?.observed("published.pageReady", value: String(value))
            },
            parser.$isLoading.dropFirst().sink { [weak self] value in
                self?.observed("published.isLoading", value: String(value))
            },
            parser.$documentID.dropFirst().sink { [weak self] value in
                self?.observed("published.documentID", value: value.uuidString)
            }
        ]
        mark("observers.attached")
    }

    func beginLoad(_ path: String) {
        loadNumber += 1
        fixture = ["a", "b", "watch"].contains(path) ? path : "other"
        navigationID = "none"
        mark("load.begin")
    }

    func returnedNavigation(_ navigation: WKNavigation?) {
        // Retain only the returned token's identity, never the navigation object.
        navigationID = navigation.map { String(describing: ObjectIdentifier($0)) } ?? "nil"
        mark("load.request.returned")
    }

    func mark(_ phase: String, value: String = "") {
        guard !finished else { return }
        guard phaseCount < 96 else { droppedPhases += 1; return }
        phaseCount += 1
        lastPhase = String(phase.prefix(64))
        write(lastPhase, value: String(value.prefix(80)))
    }

    func observed(_ event: String, value: String) {
        guard !finished else { return }
        guard observationCount < 32 else { droppedObservations += 1; return }
        observationCount += 1
        write(event, value: String(value.prefix(80)))
    }

    func finish(failures: Int?) {
        guard !finished else { return }
        parser?.setLifecycleDiagnosticSink(nil)
        subscriptions.forEach { $0.cancel() }
        subscriptions.removeAll()
        // One reserved terminal record survives either budget being exhausted.
        write("case.end", value: failures.map(String.init) ?? "unknown")
        finished = true
        parser = nil
    }

    private func parserDiagnostic(_ event: VideoParser.LifecycleDiagnosticEvent) {
        guard !finished, parserDiagnosticCount < 257 else { return }
        parserDiagnosticCount += 1
        var fields: [String: Any] = [
            "case": identity, "parser": parserIdentity, "seq": event.sequence,
            "invocation": event.invocation, "origin": event.origin, "operation": event.operation,
            "event": event.boundary, "previous_boundary": event.previousBoundary, "outcome": event.outcome,
            "entry_document": event.entryDocument.uuidString, "document": event.document.uuidString,
            "evaluated": event.evaluated, "accepted": event.accepted, "task_cancelled": event.taskCancelled,
            "elapsed_ms": (event.uptime - started) * 1000, "uptime_ms": event.uptime * 1000,
            "load": loadNumber, "last_phase": lastPhase
        ]
        fields["schema"] = "nox.browser.v2"
        fields["pid"] = ProcessInfo.processInfo.processIdentifier
        fields["has_active_navigation"] = event.hasActiveNavigation
        fields["has_load_error"] = event.hasLoadError
        fields["error_domain"] = event.errorDomain; fields["error_code"] = event.errorCode
        fields["underlying_domain"] = event.underlyingDomain; fields["underlying_code"] = event.underlyingCode
        fields["parent"] = event.parent
        fields["task"] = event.task
        if let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) {
            print("NOX_PARSER_TRACE " + String(decoding: data, as: UTF8.self))
        }
    }

    private func fixtureTag(_ url: URL?) -> String {
        guard let url else { return "nil" }
        guard url.scheme == "https", url.host == "allowed.test" else { return "other" }
        return ["/a", "/b", "/watch"].contains(url.path) ? url.path : "other"
    }

    private func write(_ event: String, value: String = "") {
        sequence += 1
        let uptime = ProcessInfo.processInfo.systemUptime
        var fields: [String: Any] = [
            "case": identity, "seq": sequence, "event": String(event.prefix(64)),
            "elapsed_ms": (uptime - started) * 1000,
            "load": loadNumber, "fixture": fixture, "navigation": ["nil", "none"].contains(navigationID) ? navigationID : "present",
            "value": value, "last_phase": lastPhase, "observers": subscriptions.count,
            "phase_events": phaseCount, "observation_events": observationCount,
            "dropped_phases": droppedPhases, "dropped_observations": droppedObservations
        ]
        // Reuse the final ordinary slot; do not enlarge either external budget.
        if event != "case.end", !externalBudgetReported, phaseCount == 96 || observationCount == 32 {
            externalBudgetReported = true
            fields["event"] = "budget.exhausted"
            fields["budget_kind"] = phaseCount == 96 ? "phase" : "observation"
        }
        fields["parser"] = parserIdentity
        fields["parser_diagnostic_events"] = parserDiagnosticCount
        fields["schema"] = "nox.browser.v2"
        fields["pid"] = ProcessInfo.processInfo.processIdentifier
        fields["task_cancelled"] = Task.isCancelled
        fields["uptime_ms"] = uptime * 1000
        if event == "case.begin" {
            fields["anchor_uptime_before"] = started
            fields["anchor_wall"] = anchorWall
            fields["anchor_uptime_after"] = anchorUptimeAfter
        }
        fields["task"] = parser?.lifecycleDiagnosticTaskIdentifier()
        if let parser {
            let view = parser.browserWebView
            fields["ready"] = parser.pageReady
            fields["parser_loading"] = parser.isLoading
            fields["web_loading"] = view.isLoading
            fields["progress"] = view.estimatedProgress.isFinite ? view.estimatedProgress : -1
            fields["document"] = parser.documentID.uuidString
            fields["has_parser_url"] = parser.currentURL != nil
            fields["has_web_url"] = view.url != nil
            fields["has_load_error"] = parser.loadErrorMessage != nil
            fields["delegate_is_parser"] = view.navigationDelegate === parser
        }
        if let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) {
            print("NOX_LIFECYCLE_TRACE " + String(decoding: data, as: UTF8.self))
        }
    }
}

@MainActor
final class BrowserLifecycleTests: XCTestCase {
    private func waitForPrerequisite(_ expectation: XCTestExpectation, trace: LifecycleTrace) async -> Bool {
        trace.mark("prerequisite.wait.begin")
        let result = await XCTWaiter.fulfillment(of: [expectation], timeout: 5)
        trace.mark("prerequisite.wait.end", value: String(describing: result))
        XCTAssertEqual(result, .completed, "Prerequisite not met: \(expectation.expectationDescription)")
        return result == .completed
    }

    private func load(_ parser: VideoParser, _ path: String, trace: LifecycleTrace) async -> Bool {
        trace.beginLoad(path)
        defer { trace.mark("load.exit") }
        let ready = expectation(description: "synthetic document ready: \(path)")
        var observation: AnyCancellable?
        defer {
            observation?.cancel()
            trace.mark("load.ready-observer.cancel.deferred")
        }
        observation = parser.$pageReady.dropFirst().filter { $0 }.prefix(1).sink { _ in
            ready.fulfill()
            trace.observed("ready.expectation.fulfilled", value: "true")
        }
        trace.mark("load.ready-observer.installed")
        trace.mark("load.request.begin")
        trace.returnedNavigation(parser.browserWebView.loadSimulatedRequest(URLRequest(url: URL(string: "https://allowed.test/" + path)!),
                                                   responseHTML: "<html><title>Synthetic</title><body>Fixture</body></html>"))
        guard await waitForPrerequisite(ready, trace: trace) else { return false }
        observation?.cancel()
        observation = nil
        trace.mark("load.ready-observer.cancel.success")
        trace.mark("load.rescan.1.begin")
        _ = await parser.rescanPage()
        trace.mark("load.rescan.1.end")
        trace.mark("load.rescan.2.begin")
        _ = await parser.rescanPage()
        trace.mark("load.rescan.2.end")
        return true
    }

    private func waitForEntry(_ gate: TestGate<Void>, trace: LifecycleTrace) async -> Bool {
        trace.mark("entry.begin")
        defer {
            gate.onOpen = nil
            trace.mark("entry.callback.cleared")
        }
        if gate.isOpen { return true }
        let entered = expectation(description: "controlled asynchronous operation entered")
        gate.onOpen = {
            entered.fulfill()
            trace.observed("entry.expectation.fulfilled", value: "true")
        }
        return await waitForPrerequisite(entered, trace: trace)
    }

    private func cleanUp(_ parser: VideoParser, controlled: ControlledParser, trace: LifecycleTrace) {
        trace.mark("cleanup.begin")
        parser.suspendDocument()
        trace.mark("cleanup.suspended")
        controlled.entered.onOpen = nil
        controlled.finish.onOpen = nil
        trace.mark("cleanup.callbacks.cleared")
        controlled.finish.open(())
        trace.mark("cleanup.finish.opened")
    }

    func testSlowAThenBThenADoesNotPopulateReturnedACache() async throws {
        let trace = LifecycleTrace(#function)
        defer { trace.finish(failures: testRun?.failureCount) }
        trace.mark("fixture.construct.begin")
        let controlled = ControlledParser(slowFirst: true)
        let registry = VideoSiteParserRegistry(parsers: [controlled])
        let parser = VideoParser(sites: SiteFlags(), registry: registry, websiteDataStore: .nonPersistent())
        trace.attach(parser)
        trace.mark("fixture.construct.end")
        defer { cleanUp(parser, controlled: controlled, trace: trace) }
        guard await load(parser, "a", trace: trace) else { return }
        let firstGeneration = parser.documentID
        trace.mark("pending.create")
        let first = Task { @MainActor in
            trace.mark("pending.parse.begin")
            defer { trace.mark("pending.parse.exit") }
            return try await parser.parseCurrentPage()
        }
        defer { first.cancel(); trace.mark("pending.cancel") }
        guard await waitForEntry(controlled.entered, trace: trace) else { return }
        guard await load(parser, "b", trace: trace) else { return }
        guard await load(parser, "a", trace: trace) else { return }
        controlled.finish.open(())
        trace.mark("finish.opened")
        trace.mark("pending.value.begin")
        do {
            _ = try await first.value
            trace.mark("pending.value.returned")
            XCTFail("Old A must be cancelled")
        } catch { trace.mark("pending.value.threw") }
        trace.mark("fresh.parse.begin")
        let fresh = try await parser.parseCurrentPage()
        trace.mark("fresh.parse.end")
        XCTAssertNotEqual(fresh.sourceDocumentID, firstGeneration)
        XCTAssertEqual(fresh.sourceDocumentID, parser.documentID)
        XCTAssertEqual(controlled.calls, 2)
        trace.mark("cached.parse.begin")
        _ = try await parser.parseCurrentPage()
        trace.mark("cached.parse.end")
        XCTAssertEqual(controlled.calls, 2, "Only the current generation may be cached")
    }

    func testSameIDPluginUpdateCancelsOldTaskAndInvalidatesCache() async throws {
        let trace = LifecycleTrace(#function)
        defer { trace.finish(failures: testRun?.failureCount) }
        trace.mark("fixture.construct.begin")
        let old = ControlledParser(slowFirst: true)
        let registry = VideoSiteParserRegistry(parsers: [old])
        let parser = VideoParser(sites: SiteFlags(), registry: registry, websiteDataStore: .nonPersistent())
        trace.attach(parser)
        trace.mark("fixture.construct.end")
        defer { cleanUp(parser, controlled: old, trace: trace) }
        guard await load(parser, "watch", trace: trace) else { return }
        trace.mark("pending.create")
        let pending = Task { @MainActor in
            trace.mark("pending.parse.begin")
            defer { trace.mark("pending.parse.exit") }
            return try await parser.parseCurrentPage()
        }
        defer { pending.cancel(); trace.mark("pending.cancel") }
        guard await waitForEntry(old.entered, trace: trace) else { return }
        trace.mark("rules.change.begin")
        let updated = ControlledParser(version: "2")
        registry.setParsers([updated])
        parser.refreshSiteRules()
        trace.mark("rules.change.end")
        old.finish.open(())
        trace.mark("finish.opened")
        trace.mark("pending.value.begin")
        do {
            _ = try await pending.value
            trace.mark("pending.value.returned")
            XCTFail("The replaced plugin must not publish")
        } catch { trace.mark("pending.value.threw") }
        trace.mark("case.rescan.begin")
        _ = await parser.rescanPage()
        trace.mark("case.rescan.end")
        trace.mark("fresh.parse.begin")
        let result = try await parser.parseCurrentPage()
        trace.mark("fresh.parse.end")
        XCTAssertEqual(result.variants.first?.quality, "2")
    }

    func testRegistryMoveChangesWinnerAndCancelsOutstandingOldOrder() async throws {
        let trace = LifecycleTrace(#function)
        defer { trace.finish(failures: testRun?.failureCount) }
        trace.mark("fixture.construct.begin")
        let first = ControlledParser(identifier: "test.first", slowFirst: true)
        let second = ControlledParser(identifier: "test.second", version: "second")
        let registry = VideoSiteParserRegistry(parsers: [first, second])
        let parser = VideoParser(sites: SiteFlags(), registry: registry, websiteDataStore: .nonPersistent())
        trace.attach(parser)
        trace.mark("fixture.construct.end")
        defer { cleanUp(parser, controlled: first, trace: trace) }
        guard await load(parser, "watch", trace: trace) else { return }
        trace.mark("pending.create")
        let pending = Task { @MainActor in
            trace.mark("pending.parse.begin")
            defer { trace.mark("pending.parse.exit") }
            return try await parser.parseCurrentPage()
        }
        defer { pending.cancel(); trace.mark("pending.cancel") }
        guard await waitForEntry(first.entered, trace: trace) else { return }
        trace.mark("rules.change.begin")
        registry.move(fromOffsets: IndexSet(integer: 1), toOffset: 0)
        parser.refreshSiteRules()
        trace.mark("rules.change.end")
        first.finish.open(())
        trace.mark("finish.opened")
        trace.mark("pending.value.begin")
        do {
            _ = try await pending.value
            trace.mark("pending.value.returned")
            XCTFail("The old priority order must not publish")
        } catch { trace.mark("pending.value.threw") }
        trace.mark("case.rescan.begin")
        _ = await parser.rescanPage()
        trace.mark("case.rescan.end")
        trace.mark("fresh.parse.begin")
        let result = try await parser.parseCurrentPage()
        trace.mark("fresh.parse.end")
        XCTAssertEqual(result.variants.first?.quality, "second")
    }

    func testDisabledParserAndHomeInvalidateOutstandingResults() async throws {
        let trace = LifecycleTrace(#function)
        defer { trace.finish(failures: testRun?.failureCount) }
        trace.mark("fixture.construct.begin")
        let controlled = ControlledParser(slowFirst: true)
        let flags = SiteFlags()
        let registry = VideoSiteParserRegistry(parsers: [controlled])
        let parser = VideoParser(sites: flags, registry: registry, websiteDataStore: .nonPersistent())
        trace.attach(parser)
        trace.mark("fixture.construct.end")
        defer { cleanUp(parser, controlled: controlled, trace: trace) }
        guard await load(parser, "watch", trace: trace) else { return }
        let generation = parser.documentID
        trace.mark("pending.create")
        let pending = Task { @MainActor in
            trace.mark("pending.parse.begin")
            defer { trace.mark("pending.parse.exit") }
            return try await parser.parseCurrentPage()
        }
        defer { pending.cancel(); trace.mark("pending.cancel") }
        guard await waitForEntry(controlled.entered, trace: trace) else { return }
        trace.mark("rules.change.begin")
        flags.enabled = false
        flags.siteAvailabilityRevision += 1
        XCTAssertFalse(parser.isCurrentDocument(generation), "Disable is effective before a SwiftUI onChange callback")
        parser.refreshSiteRules()
        trace.mark("rules.change.end")
        parser.suspendDocument()
        controlled.finish.open(())
        trace.mark("finish.opened")
        trace.mark("pending.value.begin")
        do {
            _ = try await pending.value
            trace.mark("pending.value.returned")
            XCTFail("Home must reject a late result")
        } catch { trace.mark("pending.value.threw") }
        XCTAssertFalse(parser.canParseCurrentPage)
        XCTAssertFalse(parser.isCurrentDocument(generation))
    }

    func testSPAAToBToAInvalidatesLiveContextBeforeQueuedBridgeDelivery() async throws {
        let trace = LifecycleTrace(#function)
        defer { trace.finish(failures: testRun?.failureCount) }
        trace.mark("fixture.construct.begin")
        let controlled = ControlledParser()
        let parser = VideoParser(sites: SiteFlags(), registry: VideoSiteParserRegistry(parsers: [controlled]),
                                 websiteDataStore: .nonPersistent())
        trace.attach(parser)
        trace.mark("fixture.construct.end")
        defer { cleanUp(parser, controlled: controlled, trace: trace) }
        guard await load(parser, "a", trace: trace) else { return }
        let generation = parser.documentID
        trace.mark("spa.javascript.begin")
        _ = try await parser.browserWebView.evaluateJavaScript("history.pushState({}, '', '/b'); history.pushState({}, '', '/a');")
        trace.mark("spa.javascript.end")
        trace.mark("document.validate.begin")
        do {
            try await parser.validateDocument(generation)
            trace.mark("document.validate.returned")
            XCTFail("Returning to the same URL cannot revive the original route")
        } catch { trace.mark("document.validate.threw") }
        XCTAssertFalse(parser.isCurrentDocument(generation))
    }
}
