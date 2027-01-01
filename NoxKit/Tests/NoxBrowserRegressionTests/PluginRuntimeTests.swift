import Foundation
import XCTest
@testable import NoxParsing

@MainActor
final class PluginRuntimeTests: XCTestCase {
    private let success = "{title:'ok',variants:[{url:'https://allowed.test/file.mp4',format:'mp4'}]}"

    func testMissingCookiePermissionAndOtherOriginCannotReadPageStore() async throws {
        for (permissions, target) in [([String](), "https://allowed.test/"), (["cookies"], "https://other.test/")] {
            let page = SyntheticPage()
            let source = "Nox.register({parse:async function(ctx){try {await ctx.cookies('\(target)'); throw new Error('unexpected');} catch(e) {return \(success);}}});"
            let runtime = PluginRuntime(manifest: try syntheticManifest(permissions: permissions), source: source)
            let result = try await runtime.parse(page: page)
            XCTAssertEqual(result.count, 1)
            XCTAssertTrue(page.cookieReads.isEmpty)
        }
    }

    func testSameOriginCookiePermissionWorksAndLateBridgeIsDestroyed() async throws {
        let page = SyntheticPage()
        let source = "Nox.register({parse:async function(ctx){await ctx.cookies('https://allowed.test/path'); setTimeout(function(){ctx.cookies('https://allowed.test/late');},100); return \(success);}});"
        let runtime = PluginRuntime(manifest: try syntheticManifest(permissions: ["cookies"]), source: source)
        _ = try await runtime.parse(page: page)
        XCTAssertEqual(page.cookieReads.count, 1)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(page.cookieReads.count, 1, "No callback may read cookies after parse completion")
    }

    func testNavigationDuringAwaitedPageEvalCannotReturnNewDocumentData() async throws {
        let page = SyntheticPage()
        let gate = TestGate<Void>()
        let entered = TestGate<Void>()
        page.evalBody = { _ in entered.open(()); await gate.wait(); return "synthetic" }
        let source = "Nox.register({parse:async function(ctx){await ctx.page.eval('document.title'); return \(success);}});"
        let runtime = PluginRuntime(manifest: try syntheticManifest(permissions: ["page.eval"]), source: source)
        let parse = Task { @MainActor in try await runtime.parse(page: page) }
        await awaitOpen(entered)
        page.isValid = false
        parse.cancel()
        gate.open(())
        do { _ = try await parse.value; XCTFail("A navigated document must not publish a result") } catch { }
    }
}
