import Foundation
import XCTest
@testable import NoxParsing

@MainActor
final class PluginImportScanStateTests: XCTestCase {
    func testCancelOrInspectionFailureStaysDeferredAcrossAllSupplementaryScans() {
        let state = PluginImportScanState()
        let cancelled = URL(fileURLWithPath: "/synthetic/Inbox/cancelled.nxp")
        let unreadable = URL(fileURLWithPath: "/synthetic/PrivateInbox/unreadable.nxp")
        state.updateScenePhase(isActive: true, isBackground: false)
        XCTAssertTrue(state.claimAutomatic(cancelled)) // Display, then user cancels.
        XCTAssertTrue(state.claimAutomatic(unreadable)) // Inspection fails, original remains.
        for _ in 0..<5 {
            XCTAssertFalse(state.claimAutomatic(cancelled))
            XCTAssertFalse(state.claimAutomatic(unreadable))
        }
        state.updateScenePhase(isActive: false, isBackground: false) // Alert/Files picker.
        state.updateScenePhase(isActive: true, isBackground: false)
        XCTAssertFalse(state.claimAutomatic(cancelled))
        state.updateScenePhase(isActive: false, isBackground: true)
        state.updateScenePhase(isActive: true, isBackground: false)
        XCTAssertTrue(state.claimAutomatic(cancelled))
        XCTAssertTrue(state.claimAutomatic(unreadable))
        XCTAssertFalse(state.claimAutomatic(cancelled))
    }

    func testManualRetryDoesNotReopenUnrelatedDeferredFiles() {
        let state = PluginImportScanState()
        let first = URL(fileURLWithPath: "/synthetic/Inbox/first.nxp")
        let second = URL(fileURLWithPath: "/synthetic/Inbox/second.nxp")
        XCTAssertTrue(state.claimAutomatic(first))
        XCTAssertTrue(state.claimAutomatic(second))
        XCTAssertEqual(state.explicitlyRetry([first]), [first])
        XCTAssertFalse(state.claimAutomatic(first))
        XCTAssertFalse(state.claimAutomatic(second))
    }

    func testExplicitStagingDefersManagedCopyWithoutHidingNewArrivals() {
        let state = PluginImportScanState()
        let original = URL(fileURLWithPath: "/synthetic/Inbox/a.nxp")
        let staged = URL(fileURLWithPath: "/synthetic/PrivateInbox/copy.nxp")
        state.deferUntilNextRound(original)
        state.deferUntilNextRound(staged)
        XCTAssertFalse(state.claimAutomatic(original))
        XCTAssertFalse(state.claimAutomatic(staged))
        XCTAssertTrue(state.claimAutomatic(URL(fileURLWithPath: "/synthetic/Inbox/new.nxp")))
    }
}
