import Foundation
import XCTest
import NoxCore

/// Synthetic JSON from older schemas; no application directories or defaults are accessed.
final class MetadataCompatibilityTests: XCTestCase {
    func testLegacyMetadataWithoutUpdateDatesKeepsKnownContext() throws {
        let data = Data(#"{"originalPageURL":"https://page.example/watch/1","parserName":"fixture-parser","requestHeaders":{"X-Fixture":"one"}}"#.utf8)
        let value = try JSONDecoder().decode(DownloadMetadata.self, from: data)
        XCTAssertEqual(value.originalPageURL?.absoluteString, "https://page.example/watch/1")
        XCTAssertEqual(value.parserName, "fixture-parser")
        XCTAssertEqual(value.requestHeaders, ["X-Fixture": "one"])
        XCTAssertEqual(value.updateDates, [])
        XCTAssertNil(value.completedAt)
    }

    func testEmptyLegacyMetadataDecodesAsAbsentOptionalValues() throws {
        let value = try JSONDecoder().decode(DownloadMetadata.self, from: Data("{}".utf8))
        XCTAssertTrue(value.updateDates.isEmpty)
        XCTAssertNil(value.requestHeaders)
        XCTAssertNil(value.originalPageURL)
        XCTAssertNil(value.completedAt)
    }

    func testRecordContainingOldMetadataDoesNotDiscardTheRecord() throws {
        let data = Data(#"{"id":"07D9322B-EB75-4920-94F3-37FB3C303B07","title":"Synthetic download","quality":"fixture","format":"mp4","sourceURL":"https://media.example/video.mp4","status":"paused","progress":0.25,"createdAt":0,"receivedBytes":16,"metadata":{"parserName":"old-parser"}}"#.utf8)
        let value = try JSONDecoder().decode(DownloadRecord.self, from: data)
        XCTAssertEqual(value.id.uuidString, "07D9322B-EB75-4920-94F3-37FB3C303B07")
        XCTAssertEqual(value.status, .paused)
        XCTAssertEqual(value.receivedBytes, 16)
        XCTAssertEqual(value.progress, 0.25)
        XCTAssertEqual(value.metadata?.parserName, "old-parser")
        XCTAssertEqual(value.metadata?.updateDates, [])
    }

    func testMetadataRoundTripPreservesDatesFlagsAndHeaders() throws {
        var value = DownloadMetadata()
        value.originalPageURL = URL(string: "https://page.example/watch/2")
        value.parserName = "fixture"
        value.requestHeaders = ["X-Fixture": "two", "Accept": "video/*"]
        value.allowsHTMLResponse = true
        value.isWebpageDownload = true
        value.updateDates = [Date(timeIntervalSinceReferenceDate: 123), Date(timeIntervalSinceReferenceDate: 456)]
        value.completedAt = Date(timeIntervalSinceReferenceDate: 789)
        let restored = try JSONDecoder().decode(DownloadMetadata.self, from: JSONEncoder().encode(value))
        XCTAssertEqual(restored, value)
    }

    func testUnknownMetadataFieldDoesNotEraseRecognizedValues() throws {
        let data = Data(#"{"parserName":"fixture","updateDates":[123],"futureField":{"nested":true}}"#.utf8)
        let value = try JSONDecoder().decode(DownloadMetadata.self, from: data)
        XCTAssertEqual(value.parserName, "fixture")
        XCTAssertEqual(value.updateDates, [Date(timeIntervalSinceReferenceDate: 123)])
    }
}
