import Foundation
import XCTest
import WebKit
import NoxCore
@testable import NoxParsing

// Deliberately outside #if DEBUG: native XCTest clients opt into DEBUG packages.
@MainActor
private final class PluginDeadlineTrace {
    private let identity: String
    private let scope = UUID().uuidString
    private let uptimeBefore: TimeInterval
    private let wall: TimeInterval
    private let uptimeAfter: TimeInterval
    private var sequence = 0
    private var calls = 0
    private var dropped = 0
    private var oversized = 0
    private var exhausted = false
    private var finished = false
    private var runtimeSlots: [@MainActor (PluginRuntime) -> Bool] = []
    private var adapterAttached = false
    private var detach: [@MainActor () -> Void] = []

    init(_ method: String) {
        identity = "NoxBrowserRegressionTests/PluginDeadlineTests/" + String(method.prefix(128))
        uptimeBefore = ProcessInfo.processInfo.systemUptime
        wall = Date().timeIntervalSince1970
        uptimeAfter = ProcessInfo.processInfo.systemUptime
        mark("case.begin", extra: ["anchor_uptime_before": uptimeBefore, "anchor_wall": wall,
                                  "anchor_uptime_after": uptimeAfter])
    }

    func attach(_ runtime: PluginRuntime) {
        guard !finished, !runtimeSlots.contains(where: { $0(runtime) }), runtimeSlots.count < 2 else { return }
        let identifier = runtimeSlots.count + 1
        runtimeSlots.append { [weak runtime] candidate in runtime === candidate }
        runtime.setPassiveDiagnosticSink(runtime: identifier, callOffset: calls) { [weak self] event in
            self?.accept(event)
        }
        detach.append { [weak runtime] in runtime?.setPassiveDiagnosticSink(nil) }
        mark("runtime.attached", extra: ["runtime": identifier])
    }

    func attach(_ adapter: ScriptSiteParser) {
        guard !finished, !adapterAttached else { return }
        adapterAttached = true
        adapter.setPassiveDiagnosticSink { [weak self] event in self?.accept(event) }
        detach.append { [weak adapter] in adapter?.setPassiveDiagnosticSink(nil) }
        mark("adapter.attached", extra: ["adapter": 1])
    }

    func beginCall() -> Int {
        guard !finished, calls < 2 else { return 0 }
        calls += 1
        return calls
    }

    func mark(_ phase: String, call: Int = 0, extra: [String: Any] = [:]) {
        guard !finished else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        var fields = extra
        fields["phase"] = phase; fields["call"] = call
        fields["task_cancelled"] = Task.isCancelled
        record(fields, uptime: uptime)
    }

    func weakState(runtimeNil: Bool, sandboxNil: Bool) {
        mark("release.observed", extra: ["runtime_nil": runtimeNil, "sandbox_nil": sandboxNil])
    }

    private func accept(_ event: PluginRuntime.PassiveDiagnosticEvent) {
        guard !finished else { return }
        var fields: [String: Any] = [
            "phase": event.phase, "runtime": event.runtime, "adapter": event.adapter, "call": event.call,
            "sandbox": event.sandbox, "stage": event.stage, "tag": event.tag, "result": event.result,
            "evaluated": event.evaluated, "accepted": event.accepted, "session_match": event.sessionMatches,
            "has_view": event.hasView, "has_waiter": event.hasWaiter,
            "evaluations": event.evaluations, "page_waiters": event.pageWaiters,
            "task_cancelled": event.taskCancelled
        ]
        fields["view_match"] = event.viewMatches; fields["navigation_match"] = event.navigationMatches
        fields["session"] = event.session?.uuidString
        fields["deadline"] = event.deadline?.uuidString
        fields["evaluation"] = event.evaluation?.uuidString
        fields["navigation"] = event.navigation
        fields["error_domain"] = event.errorDomain; fields["error_code"] = event.errorCode
        fields["underlying_domain"] = event.underlyingDomain; fields["underlying_code"] = event.underlyingCode
        record(fields, uptime: event.uptime)
    }

    private func record(_ fields: [String: Any], uptime: TimeInterval) {
        guard !exhausted else { dropped += 1; return }
        if sequence == 255 || fields["phase"] as? String == "budget.exhausted" {
            exhausted = true
            dropped += 1
            write(["phase": "budget.exhausted", "dropped": dropped], uptime: uptime)
            return
        }
        write(fields, uptime: uptime)
    }

    private func write(_ values: [String: Any], uptime: TimeInterval) {
        sequence += 1
        var fields = values
        fields["schema"] = "nox.runtime.v1"; fields["case"] = identity; fields["scope"] = scope
        fields["pid"] = ProcessInfo.processInfo.processIdentifier; fields["seq"] = sequence
        fields["uptime_ms"] = uptime * 1000; fields["elapsed_ms"] = (uptime - uptimeBefore) * 1000
        let prefix = "NOX_RUNTIME_TRACE "
        if let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
           prefix.utf8.count + data.count + 1 <= 1536 {
            print(prefix + String(decoding: data, as: UTF8.self))
        } else {
            oversized += 1
            let fallback: [String: Any] = ["schema": "nox.runtime.v1", "case": identity, "scope": scope,
                "pid": ProcessInfo.processInfo.processIdentifier, "seq": sequence,
                "phase": "payload.dropped", "oversized": oversized, "uptime_ms": uptime * 1000]
            if let data = try? JSONSerialization.data(withJSONObject: fallback, options: [.sortedKeys]) {
                print(prefix + String(decoding: data, as: UTF8.self))
            }
        }
    }

    func finish() {
        guard !finished else { return }
        finished = true
        detach.forEach { $0() }
        detach.removeAll(); runtimeSlots.removeAll()
        let uptime = ProcessInfo.processInfo.systemUptime
        write(["phase": "case.end", "calls": calls, "dropped": dropped, "oversized": oversized,
               "exhausted": exhausted, "task_cancelled": Task.isCancelled], uptime: uptime)
    }
}

@MainActor
final class PluginDeadlineTests: XCTestCase {
    private var diagnosticTrace: PluginDeadlineTrace?
    private let success = "{title:'ok',variants:[{url:'https://allowed.test/file.mp4',format:'mp4'}]}"

    // The XCTest waiter is deliberately independent of the production task.
    // A broken deadline fails this test without joining a stuck WebKit await.
    private final class Call {
        let completed = XCTestExpectation(description: "native plugin call returned")
        var result: Result<[VideoVariant], Error>?
        var task: Task<Void, Never>?
        weak var trace: PluginDeadlineTrace?
        var ordinal = 0
    }

    private enum TestFailure: Error { case nativeCallDidNotReturn }

    private func start(_ runtime: PluginRuntime, page: SyntheticPage) -> Call {
        diagnosticTrace?.attach(runtime)
        return observe { try await runtime.parse(page: page) }
    }

    private func observe(_ operation: @escaping @MainActor () async throws -> [VideoVariant]) -> Call {
        let call = Call()
        call.trace = diagnosticTrace
        call.ordinal = diagnosticTrace?.beginCall() ?? 0
        call.trace?.mark("caller.scheduled", call: call.ordinal)
        call.completed.assertForOverFulfill = true
        call.task = Task { @MainActor in
            call.trace?.mark("caller.begin", call: call.ordinal)
            do { call.result = .success(try await operation()) }
            catch { call.result = .failure(error) }
            let outcome: String
            switch call.result {
            case .success?: outcome = "success"
            case .failure?: outcome = "error"
            case nil: outcome = "missing"
            }
            call.trace?.mark("caller.result", call: call.ordinal, extra: ["result": outcome])
            call.trace?.mark("caller.fulfill.begin", call: call.ordinal)
            call.completed.fulfill()
            call.trace?.mark("caller.fulfill.end", call: call.ordinal)
        }
        return call
    }

    private func result(_ call: Call, timeout: TimeInterval = 8) async throws -> Result<[VideoVariant], Error> {
        call.trace?.mark("caller.wait.begin", call: call.ordinal)
        await fulfillment(of: [call.completed], timeout: timeout)
        call.trace?.mark("caller.wait.return", call: call.ordinal)
        guard let result = call.result else {
            call.task?.cancel(); call.trace?.mark("caller.cancel", call: call.ordinal)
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
        let trace = PluginDeadlineTrace(#function)
        diagnosticTrace = trace
        defer { trace.finish(); diagnosticTrace = nil }
        var runtime: PluginRuntime? = PluginRuntime(
            manifest: try syntheticManifest(),
            source: "Nox.register({parse:function(){return \(success);}}); while(true){}",
            deadlines: .init(prepare: .milliseconds(500), parse: .seconds(2))
        )
        weak var retired = runtime
        let call = start(try XCTUnwrap(runtime), page: SyntheticPage())
        defer { call.task?.cancel(); call.trace?.mark("caller.cancel", call: call.ordinal) }
        weak var retiredSandbox: WKWebView? = try await sandbox(XCTUnwrap(runtime))
        assertDeadline(try await result(call, timeout: 4), stage: .prepare)
        runtime = nil
        for _ in 0..<40 {
            if retired == nil && retiredSandbox == nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        trace.weakState(runtimeNil: retired == nil, sandboxNil: retiredSandbox == nil)
        XCTAssertNil(retired, "Expired evaluation callbacks must not retain the runtime")
        XCTAssertNil(retiredSandbox, "The expired WebView must be released without waiting for its blocked JS")

        let healthy = PluginRuntime(manifest: try syntheticManifest(id: "test.healthy"),
                                    source: "Nox.register({parse:function(){return \(success);}});",
                                    deadlines: .init(prepare: .seconds(5), parse: .seconds(2)))
        let recovery = start(healthy, page: SyntheticPage())
        defer { recovery.task?.cancel(); recovery.trace?.mark("caller.cancel", call: recovery.ordinal) }
        let variants = try await result(recovery).get()
        XCTAssertEqual(variants.first?.suggestedTitle, "ok")
    }

    func testSynchronousParseLoopReturnsAtNativeDeadlineAndSameRuntimeCanRunAgain() async throws {
        let trace = PluginDeadlineTrace(#function)
        diagnosticTrace = trace
        defer { trace.finish(); diagnosticTrace = nil }
        let source = "Nox.register({parse:function(ctx){if(ctx.path==='/blocked'){while(true){}} return \(success);}});"
        let runtime = PluginRuntime(manifest: try syntheticManifest(), source: source,
                                    deadlines: .init(prepare: .seconds(5), parse: .milliseconds(500)))
        let blockedPage = SyntheticPage()
        blockedPage.pageURL = URL(string: "https://allowed.test/blocked")!
        let blocked = start(runtime, page: blockedPage)
        defer { blocked.task?.cancel(); blocked.trace?.mark("caller.cancel", call: blocked.ordinal) }
        assertDeadline(try await result(blocked), stage: .parse)

        let recovery = start(runtime, page: SyntheticPage())
        defer { recovery.task?.cancel(); recovery.trace?.mark("caller.cancel", call: recovery.ordinal) }
        let variants = try await result(recovery).get()
        XCTAssertEqual(variants.first?.suggestedTitle, "ok")
    }

    func testCancellationReturnsWithoutWaitingForBridgeAndLateResultCannotCompleteNextParse() async throws {
        let trace = PluginDeadlineTrace(#function)
        diagnosticTrace = trace
        defer { trace.finish(); diagnosticTrace = nil }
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
        defer { oldGate.open(()); newGate.open(()); oldCall.task?.cancel(); oldCall.trace?.mark("caller.cancel", call: oldCall.ordinal) }
        await awaitOpen(oldEntered)
        XCTAssertTrue(oldEntered.isOpen)
        oldCall.task?.cancel(); oldCall.trace?.mark("caller.cancel", call: oldCall.ordinal)
        let cancelled = try await result(oldCall, timeout: 1)
        guard case .failure(let error) = cancelled else { return XCTFail("Cancelled parse returned variants") }
        XCTAssertTrue(error is CancellationError)
        XCTAssertFalse(oldGate.isOpen, "Native cancellation must return before the bridge cooperates")

        let newCall = start(runtime, page: newPage)
        defer { newCall.task?.cancel(); newCall.trace?.mark("caller.cancel", call: newCall.ordinal) }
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
        let trace = PluginDeadlineTrace(#function)
        diagnosticTrace = trace
        defer { trace.finish(); diagnosticTrace = nil }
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
        defer { oldGate.open(()); newGate.open(()); oldCall.task?.cancel(); oldCall.trace?.mark("caller.cancel", call: oldCall.ordinal) }
        await awaitOpen(oldEntered)
        XCTAssertTrue(oldEntered.isOpen)
        assertDeadline(try await result(oldCall, timeout: 2), stage: .parse)
        XCTAssertFalse(oldGate.isOpen, "Native expiry must return before the bridge cooperates")

        let newCall = start(runtime, page: newPage)
        defer { newCall.task?.cancel(); newCall.trace?.mark("caller.cancel", call: newCall.ordinal) }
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
        let trace = PluginDeadlineTrace(#function)
        diagnosticTrace = trace
        defer { trace.finish(); diagnosticTrace = nil }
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
        defer { gate.open(()); call.task?.cancel(); call.trace?.mark("caller.cancel", call: call.ordinal) }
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
        trace.weakState(runtimeNil: retired == nil, sandboxNil: retiredSandbox == nil)
        XCTAssertNil(retired, "A noncooperating page capability must not retain the retired plugin runtime")
        XCTAssertNil(retiredSandbox)
    }

    func testScriptSiteParserPropagatesNativeDeadlineAndCanBeUsedAgain() async throws {
        let trace = PluginDeadlineTrace(#function)
        diagnosticTrace = trace
        defer { trace.finish(); diagnosticTrace = nil }
        let header = #"{"apiVersion":1,"id":"test.adapter","name":"Synthetic","version":"1.0","match":{"hosts":["allowed.test"]},"permissions":[]}"#
        let source = "Nox.register({parse:function(ctx){if(ctx.path==='/blocked'){while(true){}} return \(success);}});"
        let package = try PluginPackage(text: "/* ==NoxPlugin==\n" + header + "\n==NoxPlugin== */\n" + source)
        let parser = ScriptSiteParser(package: package, origin: .imported,
                                      deadlines: .init(prepare: .seconds(5), parse: .milliseconds(500)))
        let blockedPage = SyntheticPage()
        blockedPage.pageURL = URL(string: "https://allowed.test/blocked")!
        trace.attach(parser)
        let blocked = observe { try await parser.parse(page: blockedPage) }
        defer { blocked.task?.cancel(); blocked.trace?.mark("caller.cancel", call: blocked.ordinal) }
        assertDeadline(try await result(blocked), stage: .parse)
        let recovery = observe { try await parser.parse(page: SyntheticPage()) }
        defer { recovery.task?.cancel(); recovery.trace?.mark("caller.cancel", call: recovery.ordinal) }
        let variants = try await result(recovery).get()
        XCTAssertEqual(variants.first?.suggestedTitle, "ok")
    }
}
