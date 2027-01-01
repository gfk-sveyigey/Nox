import Foundation
import XCTest
import NoxCore

final class RequestContextBoundaryTests: XCTestCase {
    private let generation = UUID(uuidString: "5B67A98C-6830-4848-B484-B27D9E2B3426")!
    private let now = Date(timeIntervalSinceReferenceDate: 1000)

    private func cookie(hostOnly: Bool = false) -> DownloadCookie {
        DownloadCookie(name: "fixture", value: "synthetic", domain: "media.example", path: "/video",
                       isSecure: true, isHTTPOnly: true, isHostOnly: hostOnly,
                       expires: Date(timeIntervalSinceReferenceDate: 1001))
    }

    func testCookieDomainPathSecureAndExpiryBoundaries() {
        let value = cookie()
        XCTAssertTrue(value.matches(URL(string: "https://cdn.media.example/video/part")!, now: now))
        for text in ["https://notmedia.example/video", "https://media.example/video-other",
                     "http://media.example/video", "https://media.example/other"] {
            XCTAssertFalse(value.matches(URL(string: text)!, now: now), text)
        }
        XCTAssertFalse(value.matches(URL(string: "https://media.example/video")!,
                                     now: Date(timeIntervalSinceReferenceDate: 1001)))
        XCTAssertFalse(cookie(hostOnly: true).matches(URL(string: "https://cdn.media.example/video")!, now: now))
    }

    func testHeadersAndCookiesRequireIndependentOriginAuthorization() throws {
        let value = DownloadRequestContext(
            sourcePageURL: URL(string: "https://media.example/watch#fragment"),
            headers: [
                DownloadScopedHeader(name: "Authorization", value: "Synthetic fixture", allowedOrigins: ["https://media.example:443"]),
                DownloadScopedHeader(name: "User-Agent", value: "NoxQualityFixture"),
                DownloadScopedHeader(name: "Cookie", value: "bypass=forbidden", allowedOrigins: ["https://media.example:443"]),
                DownloadScopedHeader(name: "X-Unscoped", value: "forbidden")
            ], cookies: [cookie()], credentialGeneration: generation,
            cookieAllowedOrigins: ["https://media.example:443"]
        )
        let allowed = try value.applying(to: URL(string: "https://media.example/video/1")!, generation: generation, now: now)
        XCTAssertEqual(allowed.value(forHTTPHeaderField: "Cookie"), "fixture=synthetic")
        XCTAssertEqual(allowed.value(forHTTPHeaderField: "Authorization"), "Synthetic fixture")
        XCTAssertEqual(allowed.value(forHTTPHeaderField: "Referer"), "https://media.example/watch")
        XCTAssertNil(allowed.value(forHTTPHeaderField: "X-Unscoped"))
        XCTAssertFalse(allowed.httpShouldHandleCookies)

        // A domain-matching cookie still needs authorization for this exact destination origin.
        for text in ["https://cdn.media.example/video/1", "https://media.example:444/video/1", "https://other.example/video/1"] {
            let other = try value.applying(to: URL(string: text)!, generation: generation, now: now)
            XCTAssertNil(other.value(forHTTPHeaderField: "Cookie"), text)
            XCTAssertNil(other.value(forHTTPHeaderField: "Authorization"), text)
            XCTAssertNil(other.value(forHTTPHeaderField: "Referer"), text)
            XCTAssertEqual(other.value(forHTTPHeaderField: "User-Agent"), "NoxQualityFixture")
        }
    }

    func testAbsentCookieAuthorizationDoesNotAuthorizeEvenMatchingCookie() throws {
        let value = DownloadRequestContext(sourcePageURL: nil, cookies: [cookie()], credentialGeneration: generation)
        let request = try value.applying(to: URL(string: "https://media.example/video")!, generation: generation, now: now)
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
    }

    func testCredentialRevocationRejectsOldGenerationAndRemovesStoredAuthentication() throws {
        let value = DownloadRequestContext(sourcePageURL: URL(string: "https://media.example/watch"), headers: [
            DownloadScopedHeader(name: "Authorization", value: "Synthetic fixture", allowedOrigins: ["https://media.example:443"]),
            DownloadScopedHeader(name: "User-Agent", value: "NoxQualityFixture")
        ], cookies: [cookie()], credentialGeneration: generation, cookieAllowedOrigins: ["https://media.example:443"])
        let next = UUID()
        XCTAssertThrowsError(try value.applying(to: URL(string: "https://media.example/video")!, generation: next, now: now))
        let withdrawn = value.withdrawingCredentials(generation: next)
        let roundTrip = try JSONDecoder().decode(DownloadRequestContext.self, from: JSONEncoder().encode(withdrawn))
        let request = try roundTrip.applying(to: URL(string: "https://media.example/video")!, generation: next, now: now)
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "NoxQualityFixture")
    }

    func testLegacyUnscopedAuthenticationIsNotReplayed() throws {
        let value = DownloadRequestContext.legacy(sourcePageURL: nil, headers: [
            "Cookie": "legacy=synthetic", "Authorization": "Synthetic fixture", "User-Agent": "NoxQualityFixture"
        ], generation: generation)
        let request = try value.applying(to: URL(string: "https://media.example/video")!, generation: generation, now: now)
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "NoxQualityFixture")
        for text in ["file:///tmp/synthetic.mp4", "https://fixture:fixture@media.example/video"] {
            XCTAssertThrowsError(try value.applying(to: URL(string: text)!, generation: generation, now: now))
        }
    }
}
