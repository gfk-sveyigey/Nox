import Foundation
import WebKit
import XCTest
import NoxCore
@testable import NoxParsing

@MainActor
final class CookieSnapshotTests: XCTestCase {
    private func set(_ cookie: HTTPCookie, in webView: WKWebView) async {
        await withCheckedContinuation { continuation in
            webView.configuration.websiteDataStore.httpCookieStore.setCookie(cookie) { continuation.resume() }
        }
    }
    private func cookie(_ name: String, domain: String, path: String = "/", secure: Bool = false,
                        expires: Date = Date().addingTimeInterval(3600)) throws -> HTTPCookie {
        var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: "synthetic-placeholder",
                                                       .domain: domain, .path: path, .expires: expires]
        // Any value for .secure marks the cookie secure, so omit it for HTTP fixtures.
        if secure { properties[.secure] = "TRUE" }
        return try XCTUnwrap(HTTPCookie(properties: properties))
    }
    func testSnapshotDoesNotCaptureUnrelatedSitesOrInapplicablePaths() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        let secureCookie = try cookie("relevant", domain: "allowed.test", path: "/media", secure: true)
        let domainSharedCookie = try cookie("domainShared", domain: ".allowed.test", path: "/media")
        XCTAssertTrue(secureCookie.isSecure)
        XCTAssertFalse(domainSharedCookie.isSecure)
        await set(secureCookie, in: webView)
        await set(domainSharedCookie, in: webView)
        await set(try cookie("expired", domain: "allowed.test", path: "/media", expires: Date().addingTimeInterval(-60)), in: webView)
        await set(try cookie("wrongPath", domain: "allowed.test", path: "/account"), in: webView)
        await set(try cookie("unrelated", domain: "other.test"), in: webView)
        let page = WKWebPageContext(webView: webView)
        let target = URL(string: "https://allowed.test/media/file.mp4")!
        let origins = [try XCTUnwrap(DownloadRequestContext.origin(of: target))]
        let cookies = try await page.downloadCookies(for: [target], allowedOrigins: origins)
        XCTAssertEqual(Set(cookies.map(\.name)), ["relevant", "domainShared"])
        let relevant = try XCTUnwrap(cookies.first { $0.name == "relevant" })
        XCTAssertEqual(relevant.path, "/media")
        XCTAssertTrue(relevant.isSecure)
        XCTAssertTrue(relevant.isHostOnly)
        XCTAssertNotNil(relevant.expires)
        let childTarget = URL(string: "https://sub.allowed.test/media/file.mp4")!
        let childSnapshot = try await page.downloadCookies(for: [childTarget], allowedOrigins: [DownloadRequestContext.origin(of: childTarget)!])
        XCTAssertEqual(childSnapshot.map(\.name), ["domainShared"])
        let insecure = URL(string: "http://allowed.test/media/file.mp4")!
        let insecureSnapshot = try await page.downloadCookies(for: [insecure], allowedOrigins: [DownloadRequestContext.origin(of: insecure)!])
        XCTAssertEqual(insecureSnapshot.map(\.name), ["domainShared"])
        let crossOrigin = try await page.downloadCookies(for: [URL(string: "https://other.test/file")!], allowedOrigins: origins)
        XCTAssertTrue(crossOrigin.isEmpty)
        let hlsCookies = try await page.downloadCookies(for: [target], allowedOrigins: origins, includesSubresources: true)
        XCTAssertEqual(Set(hlsCookies.map(\.name)), ["relevant", "domainShared", "wrongPath"])
        let generation = UUID()
        let hls = DownloadRequestContext(sourcePageURL: target, cookies: hlsCookies,
                                         credentialGeneration: generation, cookieAllowedOrigins: origins)
        let master = try hls.applying(to: target, generation: generation)
        XCTAssertFalse(master.value(forHTTPHeaderField: "Cookie")?.contains("wrongPath=") ?? false)
        let child = try hls.applying(to: URL(string: "https://allowed.test/account/child.m3u8")!, generation: generation)
        XCTAssertTrue(child.value(forHTTPHeaderField: "Cookie")?.contains("wrongPath=") == true)
        let foreign = try hls.applying(to: URL(string: "https://other.test/account/child.m3u8")!, generation: generation)
        XCTAssertNil(foreign.value(forHTTPHeaderField: "Cookie"))
    }
    func testEmptyAuthorizationCapturesNothingAndClearRevokesExistingCapability() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        await set(try cookie("relevant", domain: "allowed.test"), in: webView)
        let page = WKWebPageContext(webView: webView)
        let empty = try await page.downloadCookies(for: [URL(string: "https://allowed.test/file")!], allowedOrigins: [])
        XCTAssertTrue(empty.isEmpty)
        let clear = CredentialCaptureFence.shared.beginClearing()
        CredentialCaptureFence.shared.endClearing(clear)
        XCTAssertFalse(page.isValid)
        do { try await page.validate(); XCTFail("A new clearance generation cannot revive the old capability") } catch { }
    }
}
