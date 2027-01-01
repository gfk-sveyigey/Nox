import XCTest
@testable import NoxParsing

@MainActor
final class CredentialFenceTests: XCTestCase {
    func testPendingFilenameAndSlowCaptureRemainRevokedAfterDeletionFinishes() async throws {
        let fence = CredentialCaptureFence()
        let old = try XCTUnwrap(fence.captureToken())
        let cookieRead = TestGate<Void>()
        let started = TestGate<Void>()
        let late = Task { @MainActor in
            started.open(())
            await cookieRead.wait()
            return fence.isValid(old)
        }
        await started.wait()
        let clear = fence.beginClearing()
        XCTAssertNil(fence.captureToken())
        fence.endClearing(clear)
        cookieRead.open(())
        let accepted = await late.value
        XCTAssertFalse(accepted)
        XCTAssertFalse(fence.isValid(old))
        let fresh = try XCTUnwrap(fence.captureToken())
        XCTAssertTrue(fence.isValid(fresh))
    }

    func testOverlappingSingleDomainAndAllDeletionDoNotReopenEarly() throws {
        let fence = CredentialCaptureFence()
        let first = fence.beginClearing()
        let second = fence.beginClearing()
        fence.endClearing(first)
        XCTAssertTrue(fence.isClearing)
        XCTAssertNil(fence.captureToken())
        fence.endClearing(first)
        XCTAssertTrue(fence.isClearing)
        fence.endClearing(second)
        XCTAssertFalse(fence.isClearing)
        XCTAssertNotNil(fence.captureToken())
    }
}
