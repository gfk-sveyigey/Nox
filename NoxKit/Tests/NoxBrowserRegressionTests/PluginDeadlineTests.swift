import Foundation
import XCTest
import WebKit
import NoxCore
@testable import NoxParsing

@MainActor
final class PluginDeadlineTests: XCTestCase {
    private let success = "{title:'ok',variants:[{url:'https://allowed.test/file.mp4',format:'mp4'}]}"

    // The XCTest waiter is deliberately independent of the production task.
    // A broken deadline fails this test without joining a stuck WebKit await.
    private final class Call {
        let completed = XCTestExpectation(description: "native plugin call returned")
        var result: Result<[VideoVariant], Error>?
        var task: Task<Void, Never>?
    }

    private enum TestFailure: Error { case nativeCallDidNotReturn }

    private func start(_ runtime: PluginRuntime, page: SyntheticPage) -> Call {
        observe { try await runtime.parse(page: page) }
    }

    private func observe(_ operation: @escaping @MainActor () async throws -> [VideoVariant]) -> Call {
        let call = Call()
        call.completed.assertForOverFulfill = true
        call.task = Task { @MainActor in
            do { call.result = .success(try await operation()) }
            catch { call.result = .failure(error) }
            call.completed.fulfill()
        }
        return call
    }

    private func result(_ call: Call, timeout: TimeInterval = 8) async throws -> Result<[VideoVariant], Error> {
        await fulfillment(of: [call.completed], timeout: timeout)
        guard let result = call.result else {
            call.task?.cancel()
            throw TestFailure.nativeCallDidNotReturn
        }
        call.task = nil
        return result
    }

    private func sandbox(_ runtime: PluginRuntime) async throws -> WKWebView {
        for _ in 0..<200 {
            if let webView = runtime.webView { return webView }
            try await Task.sleep(for: .milliseconds(5))
        }
        return try XCTUnwrap(runtime.webView, "The production runtime must create its WebKit sandbox")
    }

    private func assertDeadline(_ result: Result<[VideoVariant], Error>, stage: PluginRuntime.Stage,
                                file: StaticString = #filePath, line: UInt = #line) {
        switch result {
        case .success:
            XCTFail("The synchronous plugin must hit its native deadline", file: file, line: line)
        case .failure(let error):
            guard let deadline = error as? PluginRuntime.DeadlineExceeded else {
                XCTFail("Expected a native deadline, received \(error)", file: file, line: line)
                return
            }
            XCTAssertEqual(deadline.stage, stage, file: file, line: line)
            XCTAssertFalse(deadline.localizedDescription.isEmpty, file: file, line: line)
        }
    }

    func testTopLevelSynchronousLoopReturnsAtNativePrepareDeadlineAndReleasesRuntime() async throws {
        var runtime: PluginRuntime? = PluginRuntime(
            manifest: try syntheticManifest(),
            source: "Nox.register({parse:function(){return \(success);}}); while(true){}",
            deadlines: .init(prepare: .milliseconds(500), parse: .seconds(2))
        )
        weak var retired = runtime
        let call = start(try XCTUnwrap(runtime), page: SyntheticPage())
        defer { call.task?.cancel() }
        weak var retiredSandbox: WKWebView? = try await sandbox(XCTUnwrap(runtime))
        assertDeadline(try await result(call, timeout: 4), stage: .prepare)
        runtime = nil
        for _ in 0..<40 {
            if retired == nil && retiredSandbox == nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNil(retired, "Expired evaluation callbacks must not retain the runtime")
        XCTAssertNil(retiredSandbox, "The expired WebView must be released without waiting for its blocked JS")

        let healthy = PluginRuntime(manifest: try syntheticManifest(id: "test.healthy"),
                                    source: "Nox.register({parse:function(){return \(success);}});",
                                    deadlines: .init(prepare: .seconds(5), parse: .seconds(2)))
        let recovery = start(healthy, page: SyntheticPage())
        defer { recovery.task?.cancel() }
        let variants = try await result(recovery).get()
        XCTAssertEqual(variants.first?.suggestedTitle, "ok")
    }

    func testSynchronousParseLoopReturnsAtNativeDeadlineAndSameRuntimeCanRunAgain() async throws {
        let source = "Nox.register({parse:function(ctx){if(ctx.path==='/blocked'){while(true){}} return \(success);}});"
        let runtime = PluginRuntime(manifest: try syntheticManifest(), source: source,
                                    deadlines: .init(prepare: .seconds(5), parse: .milliseconds(500)))
        let blockedPage = SyntheticPage()
        blockedPage.pageURL = URL(string: "https://allowed.test/blocked")!
        let blocked = start(runtime, page: blockedPage)
        defer { blocked.task?.cancel() }
        assertDeadline(try await result(blocked), stage: .parse)

        let recovery = start(runtime, page: SyntheticPage())
        defer { recovery.task?.cancel() }
        let variants = try await result(recovery).get()
        XCTAssertEqual(variants.first?.suggestedTitle, "ok")
    }

    func testCancellationReturnsWithoutWaitingForBridgeAndLateResultCannotCompleteNextParse() async throws {
        let oldGate = TestGate<Void>()
        let oldEntered = TestGate<Void>()
        let newGate = TestGate<Void>()
        let newEntered = TestGate<Void>()
        let oldPage = SyntheticPage()
        let newPage = SyntheticPage()
        oldPage.evalBody = { _ in oldEntered.open(()); await oldGate.wait(); return "old" }
        newPage.evalBody = { _ in newEntered.open(()); await newGate.wait(); return "new" }
        let source = "Nox.register({parse:async function(ctx){var title=await ctx.page.eval('document.title');return {title:title,variants:[{url:'https://allowed.test/file.mp4',format:'mp4'}]};}});"
        let runtime = PluginRuntime(manifest: try syntheticManifest(permissions: ["page.eval"]), source: source,
                                    deadlines: .init(prepare: .seconds(5), parse: .seconds(20)))
        let oldCall = start(runtime, page: oldPage)
        defer { oldGate.open(()); newGate.open(()); oldCall.task?.cancel() }
        await awaitOpen(oldEntered)
        XCTAssertTrue(oldEntered.isOpen)
        oldCall.task?.cancel()
        let cancelled = try await result(oldCall, timeout: 1)
        guard case .failure(let error) = cancelled else { return XCTFail("Cancelled parse returned variants") }
        XCTAssertTrue(error is CancellationError)
        XCTAssertFalse(oldGate.isOpen, "Native cancellation must return before the bridge cooperates")

        let newCall = start(runtime, page: newPage)
        defer { newCall.task?.cancel() }
        await awaitOpen(newEntered)
        XCTAssertTrue(newEntered.isOpen)
        oldGate.open(())
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(newCall.result, "An old bridge callback must not resolve a new session's matching JS request ID")
        newGate.open(())
        let variants = try await result(newCall, timeout: 2).get()
        XCTAssertEqual(variants.first?.suggestedTitle, "new")
    }

    func testDeadlineReturnsWithoutWaitingForBridgeAndLateResultCannotCompleteNextParse() async throws {
        let oldGate = TestGate<Void>()
        let oldEntered = TestGate<Void>()
        let newGate = TestGate<Void>()
        let newEntered = TestGate<Void>()
        let oldPage = SyntheticPage()
        let newPage = SyntheticPage()
        oldPage.evalBody = { _ in oldEntered.open(()); await oldGate.wait(); return "expired" }
        newPage.evalBody = { _ in newEntered.open(()); await newGate.wait(); return "current" }
        let source = "Nox.register({parse:async function(ctx){var title=await ctx.page.eval('document.title');return {title:title,variants:[{url:'https://allowed.test/file.mp4',format:'mp4'}]};}});"
        let runtime = PluginRuntime(manifest: try syntheticManifest(permissions: ["page.eval"]), source: source,
                                    deadlines: .init(prepare: .seconds(5), parse: .milliseconds(700)))
        let oldCall = start(runtime, page: oldPage)
        defer { oldGate.open(()); newGate.open(()); oldCall.task?.cancel() }
        await awaitOpen(oldEntered)
        XCTAssertTrue(oldEntered.isOpen)
        assertDeadline(try await result(oldCall, timeout: 2), stage: .parse)
        XCTAssertFalse(oldGate.isOpen, "Native expiry must return before the bridge cooperates")

        let newCall = start(runtime, page: newPage)
        defer { newCall.task?.cancel() }
        await awaitOpen(newEntered)
        XCTAssertTrue(newEntered.isOpen)
        oldGate.open(())
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(newCall.result)
        newGate.open(())
        let variants = try await result(newCall, timeout: 2).get()
        XCTAssertEqual(variants.first?.suggestedTitle, "current")
    }

    func testExpiredRuntimeIsReleasedEvenWhilePageBridgeHasNotReturned() async throws {
        let gate = TestGate<Void>()
        let entered = TestGate<Void>()
        let page = SyntheticPage()
        page.evalBody = { _ in entered.open(()); await gate.wait(); return "late" }
        let source = "Nox.register({parse:async function(ctx){await ctx.page.eval('document.title'); return \(success);}});"
        var runtime: PluginRuntime? = PluginRuntime(
            manifest: try syntheticManifest(permissions: ["page.eval"]), source: source,
            deadlines: .init(prepare: .seconds(5), parse: .milliseconds(500))
        )
        weak var retired = runtime
        let call = start(try XCTUnwrap(runtime), page: page)
        defer { gate.open(()); call.task?.cancel() }
        await awaitOpen(entered)
        XCTAssertTrue(entered.isOpen)
        weak var retiredSandbox: WKWebView? = try XCTUnwrap(runtime?.webView)
        assertDeadline(try await result(call, timeout: 2), stage: .parse)
        runtime = nil
        for _ in 0..<40 {
            if retired == nil && retiredSandbox == nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(gate.isOpen)
        XCTAssertNil(retired, "A noncooperating page capability must not retain the retired plugin runtime")
        XCTAssertNil(retiredSandbox)
    }

    func testScriptSiteParserPropagatesNativeDeadlineAndCanBeUsedAgain() async throws {
        let header = #"{"apiVersion":1,"id":"test.adapter","name":"Synthetic","version":"1.0","match":{"hosts":["allowed.test"]},"permissions":[]}"#
        let source = "Nox.register({parse:function(ctx){if(ctx.path==='/blocked'){while(true){}} return \(success);}});"
        let package = try PluginPackage(text: "/* ==NoxPlugin==\n" + header + "\n==NoxPlugin== */\n" + source)
        let parser = ScriptSiteParser(package: package, origin: .imported,
                                      deadlines: .init(prepare: .seconds(5), parse: .milliseconds(500)))
        let blockedPage = SyntheticPage()
        blockedPage.pageURL = URL(string: "https://allowed.test/blocked")!
        let blocked = observe { try await parser.parse(page: blockedPage) }
        defer { blocked.task?.cancel() }
        assertDeadline(try await result(blocked), stage: .parse)
        let recovery = observe { try await parser.parse(page: SyntheticPage()) }
        defer { recovery.task?.cancel() }
        let variants = try await result(recovery).get()
        XCTAssertEqual(variants.first?.suggestedTitle, "ok")
    }
}
