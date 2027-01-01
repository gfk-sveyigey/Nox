import XCTest
@testable import NoxParsing
import NoxCore

@MainActor
final class PageIdentityTests: XCTestCase {
    func testSlowACompletionCannotCommitToBOrReturnedA() async {
        let identity = PageOperationIdentity()
        let a = identity.generation
        let gate = TestGate<Void>()
        let entered = TestGate<Void>()
        let slow = Task { @MainActor () -> Bool in
            entered.open(())
            await gate.wait()
            do { try identity.check(a); return true } catch { return false }
        }
        await entered.wait()
        let b = identity.invalidate()
        let returnedA = identity.invalidate()
        XCTAssertNotEqual(a, b)
        XCTAssertNotEqual(a, returnedA)
        gate.open(())
        let committed = await slow.value
        XCTAssertFalse(committed)
        XCTAssertTrue(identity.isCurrent(returnedA))
    }

    func testCancellationRejectsCurrentGenerationAsWell() async {
        let identity = PageOperationIdentity()
        let current = identity.generation
        let gate = TestGate<Void>()
        let slow = Task { @MainActor () -> Bool in
            await gate.wait()
            do { try identity.check(current); return true } catch { return false }
        }
        slow.cancel()
        gate.open(())
        let result = await slow.value
        XCTAssertFalse(result)
    }

    func testOriginUsesCorePolicyAndDefaultPort() {
        let implicit = URL(string: "https://EXAMPLE.test/path")!
        let explicit = URL(string: "https://example.test:443/other")!
        XCTAssertTrue(BrowserOrigin.isSame(implicit, explicit))
        XCTAssertEqual(BrowserOrigin.value(implicit), DownloadRequestContext.origin(of: implicit))
        XCTAssertFalse(BrowserOrigin.isSame(implicit, URL(string: "https://sub.example.test")!))
        XCTAssertFalse(BrowserOrigin.isSame(implicit, URL(string: "http://example.test")!))
        XCTAssertNil(BrowserOrigin.value(URL(string: "https://user@example.test")!))
    }
}
