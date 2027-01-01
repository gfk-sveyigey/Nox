import Foundation
import XCTest
@testable import NoxParsing

@MainActor
final class PluginNetworkTests: XCTestCase {
    func testAllowedToForbiddenRedirectNeverContactsForbiddenHost() async throws {
        let page = SyntheticPage()
        var contacted: [String] = []
        let loader = PluginNetworkLoader { request, _ in
            contacted.append(request.url!.host!)
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil,
                                            headerFields: ["Location": "https://forbidden.test/secret"])!)
        }
        do {
            _ = try await loader.load(URLRequest(url: page.pageURL!), manifest: syntheticManifest(permissions: ["http"]),
                                      page: page, useCookies: false, maxBytes: 1024, returnRedirectURL: false,
                                      validate: { try await page.validate() }, received: { _ in })
            XCTFail("A forbidden redirect must fail before the next request")
        } catch { }
        XCTAssertEqual(contacted, ["allowed.test"])
    }

    func testReturnRedirectURLDoesNotFollowDisallowedLocation() async throws {
        let page = SyntheticPage()
        var count = 0
        let loader = PluginNetworkLoader { request, _ in
            count += 1
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil,
                                            headerFields: ["Location": "https://forbidden.test/secret"])!)
        }
        let result = try await loader.load(URLRequest(url: page.pageURL!), manifest: syntheticManifest(permissions: ["http"]),
                                           page: page, useCookies: false, maxBytes: 1024, returnRedirectURL: true,
                                           validate: { try await page.validate() }, received: { _ in })
        XCTAssertEqual(count, 1)
        XCTAssertEqual(result.blockedRedirect?.host, "forbidden.test")
        XCTAssertTrue(result.data.isEmpty)
    }

    func testCrossOriginStripsSensitiveHeadersAndNeverUsesCookieJar() async throws {
        let page = SyntheticPage()
        var requests: [URLRequest] = []
        let loader = PluginNetworkLoader { request, _ in
            requests.append(request)
            let headers = requests.count == 1 ? ["Location": "https://second.test/ok"] : [:]
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: requests.count == 1 ? 302 : 200,
                                            httpVersion: nil, headerFields: headers)!)
        }
        var request = URLRequest(url: page.pageURL!)
        request.setValue("synthetic", forHTTPHeaderField: "Authorization")
        request.setValue("synthetic", forHTTPHeaderField: "X-Private")
        request.setValue("synthetic", forHTTPHeaderField: "Cookie")
        request.setValue("https://allowed.test", forHTTPHeaderField: "Origin")
        request.setValue("Synthetic agent", forHTTPHeaderField: "User-Agent")
        _ = try await loader.load(request, manifest: syntheticManifest(permissions: ["http"], network: ["allowed.test", "second.test"]),
                                  page: page, useCookies: false, maxBytes: 1024, returnRedirectURL: false,
                                  validate: { try await page.validate() }, received: { _ in })
        XCTAssertEqual(requests.count, 2)
        for request in requests {
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        }
        XCTAssertNil(requests[1].value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(requests[1].value(forHTTPHeaderField: "X-Private"))
        XCTAssertNil(requests[1].value(forHTTPHeaderField: "Origin"))
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "User-Agent"), "Synthetic agent")
    }

    func testCookiePermissionAndScopeFailBeforeNetworkOrCookieRead() async throws {
        let page = SyntheticPage()
        var count = 0
        let loader = PluginNetworkLoader { request, _ in
            count += 1
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        for permission in [false, true] {
            do {
                _ = try await loader.load(URLRequest(url: URL(string: "https://second.test/file")!),
                    manifest: syntheticManifest(permissions: permission ? ["http", "cookies"] : ["http"], network: ["second.test"]),
                    page: page, useCookies: true, maxBytes: 1024, returnRedirectURL: false,
                    validate: { try await page.validate() }, received: { _ in })
                XCTFail("Cookie capability must be permission and origin scoped")
            } catch { }
        }
        XCTAssertEqual(count, 0)
        XCTAssertTrue(page.cookieReads.isEmpty)
    }

    func testNavigationBetweenHopsPreventsSecondRequest() async throws {
        let page = SyntheticPage()
        var count = 0
        let loader = PluginNetworkLoader { request, _ in
            count += 1
            page.isValid = false
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil,
                                            headerFields: ["Location": "https://allowed.test/next"])!)
        }
        do {
            _ = try await loader.load(URLRequest(url: page.pageURL!), manifest: syntheticManifest(permissions: ["http"]),
                                      page: page, useCookies: false, maxBytes: 1024, returnRedirectURL: false,
                                      validate: { try await page.validate() }, received: { _ in })
            XCTFail("Navigation must invalidate in-flight parsing")
        } catch { }
        XCTAssertEqual(count, 1)
    }

    func testSameOriginRedirectRecomputesCookiesForEachPath() async throws {
        let page = SyntheticPage()
        var requests: [URLRequest] = []
        let loader = PluginNetworkLoader { request, _ in
            requests.append(request)
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: requests.count == 1 ? 302 : 200,
                httpVersion: nil, headerFields: requests.count == 1 ? ["Location": "/media/file"] : nil)!)
        }
        _ = try await loader.load(URLRequest(url: page.pageURL!), manifest: syntheticManifest(permissions: ["http", "cookies"]),
            page: page, useCookies: true, maxBytes: 1024, returnRedirectURL: false,
            validate: { try await page.validate() }, received: { _ in })
        XCTAssertEqual(page.cookieReads.map(\.path), ["/watch", "/media/file"])
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "Cookie") != nil && !$0.httpShouldHandleCookies })
    }

    func testCrossOrigin307CannotReplayBodyOrCredentials() async throws {
        let page = SyntheticPage()
        var count = 0
        let loader = PluginNetworkLoader { request, _ in
            count += 1
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 307, httpVersion: nil,
                                            headerFields: ["Location": "https://second.test/post"])!)
        }
        var request = URLRequest(url: page.pageURL!)
        request.httpMethod = "POST"
        request.httpBody = Data("synthetic-body".utf8)
        do {
            _ = try await loader.load(request, manifest: syntheticManifest(permissions: ["http"], network: ["allowed.test", "second.test"]),
                page: page, useCookies: false, maxBytes: 1024, returnRedirectURL: false,
                validate: { try await page.validate() }, received: { _ in })
            XCTFail("A cross-origin 307 cannot forward a potentially credential-bearing body")
        } catch { }
        XCTAssertEqual(count, 1)
    }

    func testRequestBudgetCountsEveryRedirectBeforeSending() async throws {
        let page = SyntheticPage()
        var contacted = 0
        var authorized = 0
        let loader = PluginNetworkLoader { request, _ in
            contacted += 1
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil,
                                            headerFields: ["Location": "/loop"])!)
        }
        do {
            _ = try await loader.load(URLRequest(url: page.pageURL!), manifest: syntheticManifest(permissions: ["http"]),
                page: page, useCookies: false, maxBytes: 1024, returnRedirectURL: false,
                validate: { try await page.validate() }, willRequest: {
                    guard authorized < 2 else { throw CancellationError() }
                    authorized += 1
                }, received: { _ in })
            XCTFail("The request budget must stop a redirect chain")
        } catch { }
        XCTAssertEqual(contacted, 2)
    }

    func testDefaultPortAndSchemeAreCheckedBeforeNetwork() throws {
        let manifest = try syntheticManifest(permissions: ["http"])
        XCTAssertTrue(manifest.allowsNetwork(URL(string: "https://allowed.test:443/a")!))
        XCTAssertFalse(manifest.allowsNetwork(URL(string: "https://allowed.test:8443/a")!))
        XCTAssertFalse(manifest.allowsNetwork(URL(string: "file://allowed.test/a")!))
        XCTAssertFalse(manifest.allowsNetwork(URL(string: "https://user@allowed.test/a")!))
        XCTAssertFalse(manifest.allowsNetwork(URL(string: "https://allowed.test.attacker.test/a")!))
    }

    func testStreamingLimitStopsChunkedBodyBeforeUnboundedBuffering() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SyntheticBodyProtocol.self]
        let loader = BoundedHTTPHop(limit: 4, configuration: configuration)
        do {
            _ = try await loader.load(URLRequest(url: URL(string: "https://allowed.test/chunked")!))
            XCTFail("A body larger than the streaming limit must fail")
        } catch { }
    }
}

private final class SyntheticBodyProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200,
                                                            httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data([1, 2, 3]))
        client?.urlProtocol(self, didLoad: Data([4, 5, 6]))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
