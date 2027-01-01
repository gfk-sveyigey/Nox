import Foundation
import XCTest
import NoxCore

final class ResponseIntegrityTests: XCTestCase {
    private let url = URL(string: "https://media.example/fixture.mp4")!

    private func response(status: Int = 206, headers: [String: String] = [:], url: URL? = nil) throws -> HTTPURLResponse {
        var fields = ["Content-Type": "video/mp4", "Content-Range": "bytes 4-7/8", "Content-Length": "4", "ETag": "\"fixture-v1\""]
        fields.merge(headers) { _, new in new }
        return try XCTUnwrap(HTTPURLResponse(url: url ?? self.url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: fields))
    }

    private var identity: DownloadResourceIdentity {
        DownloadResourceIdentity(finalURL: url, strongETag: "\"fixture-v1\"", totalBytes: 8)
    }

    func testExactRangeAndStrongResourceIdentityAreAccepted() throws {
        XCTAssertNoThrow(try DownloadResponseValidation.validate(response(), bytes: 4, identity: identity, range: 4...7, allowsHTML: false))
        XCTAssertNil(DownloadResourceIdentity.strongETag("W/\"fixture-v1\""))
    }

    func testSameLengthWrongRangeOrChangedResourceIsRejected() throws {
        for headers in [["Content-Range": "bytes 0-3/8"], ["Content-Range": "bytes 4-7/12"], ["ETag": "\"fixture-v2\""]] {
            XCTAssertThrowsError(try DownloadResponseValidation.validate(response(headers: headers), bytes: 4, identity: identity, range: 4...7, allowsHTML: false))
        }
        XCTAssertThrowsError(try DownloadResponseValidation.validate(response(status: 200), bytes: 4, identity: identity, range: 4...7, allowsHTML: false))
        XCTAssertThrowsError(try DownloadResponseValidation.validate(response(), bytes: 3, identity: identity, range: 4...7, allowsHTML: false))
    }

    func testErrorBodyAndUnexpectedEncodingCannotBecomeSuccessfulMedia() throws {
        for headers in [["Content-Type": "text/html"], ["Content-Type": "application/json"], ["Content-Encoding": "gzip"]] {
            XCTAssertThrowsError(try DownloadResponseValidation.validate(response(headers: headers), bytes: 4, identity: identity, range: 4...7, allowsHTML: false))
        }
        XCTAssertThrowsError(try DownloadResponseValidation.validate(response(status: 403), bytes: 4, identity: identity, range: 4...7, allowsHTML: false))
    }

    func testExplicitWebpageDownloadMayContainHTMLButStillChecksLength() throws {
        let value = DownloadResourceIdentity(finalURL: url, strongETag: nil, totalBytes: 4)
        let html = try response(status: 200, headers: ["Content-Type": "text/html"])
        XCTAssertNoThrow(try DownloadResponseValidation.validate(html, bytes: 4, identity: value, range: nil, allowsHTML: true))
        XCTAssertThrowsError(try DownloadResponseValidation.validate(html, bytes: 4, identity: value, range: nil, allowsHTML: false))
        XCTAssertThrowsError(try DownloadResponseValidation.validate(html, bytes: 3, identity: value, range: nil, allowsHTML: true))
    }
}
