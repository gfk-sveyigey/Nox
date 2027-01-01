import XCTest
import Foundation
import CommonCrypto
import NoxCore
@testable import NoxDownload

final class DownloadFixtureProtocol: URLProtocol, @unchecked Sendable {
    typealias Response = (Int, [String: String], Data)
    private static let lock = NSLock()
    private static var handler: ((URLRequest) throws -> Response)?
    static func install(_ work: @escaping (URLRequest) throws -> Response) {
        lock.lock(); handler = work; lock.unlock()
    }
    private static func respond(_ request: URLRequest) throws -> Response {
        lock.lock(); let callback = handler; lock.unlock()
        let handler = try XCTUnwrap(callback)
        return try handler(request)
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let result = try Self.respond(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: result.0, httpVersion: "HTTP/1.1", headerFields: result.1)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !result.2.isEmpty { client?.urlProtocol(self, didLoad: result.2) }
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DownloadFixtureProtocol.self]
        return configuration
    }
}

private final class RequestLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [URLRequest] = []
    func append(_ request: URLRequest) { lock.lock(); values.append(request); lock.unlock() }
    var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return values }
}

final class DownloadP1NetworkTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("NoxDownloadNetworkP1-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    private let base = URL(string: "https://media.fixture.invalid/master.m3u8")!
    private func context() -> DownloadRequestContext {
        .init(sourcePageURL: nil, headers: [.init(name: "User-Agent", value: "Fixture/1")], credentialGeneration: UUID())
    }
    private func transport(_ snapshot: DownloadRequestContext, gate: DownloadRunGuard) -> DownloadHTTPClient {
        .init(context: snapshot, runGuard: gate, allowsCellularAccess: false, configuration: DownloadFixtureProtocol.configuration)
    }
    private func engine() -> HLSDownloader {
        .init(concurrency: 2, partsRoot: root.appendingPathComponent("Parts"), stagingRoot: root.appendingPathComponent("Staging"),
              configuration: DownloadFixtureProtocol.configuration)
    }
    private func ts(_ byte: UInt8) -> Data {
        var data = Data()
        for index in 0..<3 {
            data.append(contentsOf: [0x47, 0x40, 0x00, 0x10 | UInt8(index)])
            data.append(Data(repeating: byte, count: 184))
        }
        return data
    }

    func testHeaderOnlyProbeCancelsLargeIgnoredRangeWithoutCollectingBody() async throws {
        let ledger = RequestLedger()
        DownloadFixtureProtocol.install { request in
            ledger.append(request)
            return (200, ["Content-Length": "999999999999", "Content-Type": "application/octet-stream"], Data())
        }
        let gate = DownloadRunGuard(recordID: UUID(), token: UUID())
        let result = try await transport(context(), gate: gate).fetch(base, limit: 1, headersOnly: true, range: "bytes=0-0")
        XCTAssertEqual(result.0.count, 0)
        XCTAssertEqual(result.1.statusCode, 200)
        XCTAssertEqual(ledger.requests.first?.value(forHTTPHeaderField: "Range"), "bytes=0-0")
    }

    func testRedirectRebuildsScopeAtEveryHopAndRejectsRevokedInFlightWork() async throws {
        let epoch = UUID(), ledger = RequestLedger()
        let origin = "https://media.fixture.invalid:443"
        let snapshot = DownloadRequestContext(sourcePageURL: nil,
            headers: [.init(name: "Authorization", value: "Bearer synthetic", allowedOrigins: [origin]), .init(name: "User-Agent", value: "Fixture/1")],
            cookies: [.init(name: "auth", value: "synthetic", domain: "fixture.invalid", path: "/", isSecure: true, isHTTPOnly: true, isHostOnly: false)],
            credentialGeneration: epoch, cookieAllowedOrigins: [origin])
        DownloadFixtureProtocol.install { request in
            ledger.append(request)
            if request.url!.host == "media.fixture.invalid" {
                return (302, ["Location": "https://cdn.fixture.invalid/next"], Data())
            }
            return (200, ["Content-Length": "4"], Data("safe".utf8))
        }
        let gate = DownloadRunGuard(recordID: UUID(), token: UUID())
        let result = try await transport(snapshot, gate: gate).fetch(base, limit: 100)
        XCTAssertEqual(result.0, Data("safe".utf8))
        XCTAssertEqual(ledger.requests.count, 2)
        XCTAssertNotNil(ledger.requests[0].value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(ledger.requests[1].value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(ledger.requests[1].value(forHTTPHeaderField: "Cookie"))
        XCTAssertEqual(ledger.requests[1].value(forHTTPHeaderField: "User-Agent"), "Fixture/1")
        DownloadFixtureProtocol.install { _ in gate.invalidate(); return (200, [:], Data("late".utf8)) }
        do { _ = try await transport(snapshot, gate: gate).fetch(base, limit: 100); XCTFail("Revoked work completed") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testSupportedHLSHighestVariantProducesVerifiedTSAndCrossRunRefetches() async throws {
        let first = ts(1), second = ts(2), ledger = RequestLedger()
        let manifest = "#EXTM3U\n#EXTINF:1,\na.ts\n#EXTINF:1,\nb.ts\n#EXT-X-ENDLIST\n"
        DownloadFixtureProtocol.install { request in
            ledger.append(request)
            switch request.url!.path {
            case "/master.m3u8":
                return (200, [:], Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nlow.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=20\nhigh.m3u8\n".utf8))
            case "/high.m3u8": return (200, [:], Data(manifest.utf8))
            case "/a.ts": return (200, [:], first)
            case "/b.ts": return (200, [:], second)
            default: XCTFail("Unexpected variant selected"); return (404, [:], Data())
            }
        }
        let id = UUID(), snapshot = context(), gate = DownloadRunGuard(recordID: UUID(), token: UUID())
        let output = try await engine().download(recordID: id, playlistURL: base, context: snapshot, runGuard: gate)
        XCTAssertEqual(output.fileExtension, "ts")
        XCTAssertEqual(try Data(contentsOf: output.url), first + second)
        XCTAssertFalse(ledger.requests.contains { $0.url?.path == "/low.m3u8" })
        gate.invalidate()
        DownloadFixtureProtocol.install { request in
            ledger.append(request)
            if request.url!.path == "/master.m3u8" { return (200, [:], Data(manifest.utf8)) }
            return (200, [:], second)
        }
        let next = try await engine().download(recordID: id, playlistURL: base, context: snapshot,
            runGuard: DownloadRunGuard(recordID: id, token: UUID()))
        XCTAssertEqual(try Data(contentsOf: next.url), second + second)
    }

    func testHLSRejectsEmptyHTMLAndBadSegmentsAfterBoundedRetries() async throws {
        let manifest = "#EXTM3U\n#EXTINF:1,\nbad.ts\n#EXT-X-ENDLIST\n"
        for payload in [Data(), Data("<html>synthetic error</html>".utf8), Data(repeating: 1, count: 564)] {
            let ledger = RequestLedger()
            DownloadFixtureProtocol.install { request in
                ledger.append(request)
                if request.url!.path == "/master.m3u8" { return (200, [:], Data(manifest.utf8)) }
                return (200, [:], payload)
            }
            do {
                _ = try await engine().download(recordID: UUID(), playlistURL: base, context: context(),
                                                runGuard: DownloadRunGuard(recordID: UUID(), token: UUID()))
                XCTFail("Non-media 200 response accepted")
            } catch { XCTAssertLessThanOrEqual(ledger.requests.filter { $0.url?.path == "/bad.ts" }.count, 3) }
        }
    }

    func testHLSIODrainTicketBridgesMergeIntoPublicationAndReleasesOnError() async throws {
        let registry = DownloadCallbackRegistry(), publication = DownloadWorkTicket(registry: registry)
        let payload = ts(2)
        let manifest = Data("#EXTM3U\n#EXTINF:1,\na.ts\n#EXT-X-ENDLIST\n".utf8)
        DownloadFixtureProtocol.install { request in
            if request.url!.path == "/master.m3u8" { return (200, [:], manifest) }
            return (200, [:], payload)
        }
        let id = UUID()
        _ = try await engine().download(recordID: id, playlistURL: base, context: context(),
            runGuard: DownloadRunGuard(recordID: id, token: UUID()), ioActivity: { active in
                if active { registry.beginWork() } else { registry.endWork() }
            }, onOutputReady: { publication.begin() })
        XCTAssertEqual(registry.pendingWork, 1, "Publication owns the activity after merge returns")
        publication.end()
        XCTAssertEqual(registry.pendingWork, 0)
        DownloadFixtureProtocol.install { _ in (200, [:], Data("<html>failure</html>".utf8)) }
        do {
            _ = try await engine().download(recordID: UUID(), playlistURL: base, context: context(),
                runGuard: DownloadRunGuard(recordID: UUID(), token: UUID()), ioActivity: { active in
                    if active { registry.beginWork() } else { registry.endWork() }
                }, onOutputReady: { publication.begin() })
            XCTFail("Invalid manifest completed")
        } catch { XCTAssertEqual(registry.pendingWork, 0, "Throwing paths must release every I/O ticket") }
    }

    func testHLSUnsupportedManifestFeaturesFailExplicitly() throws {
        let prefix = "#EXTM3U\n", end = "#EXTINF:1,\na.ts\n#EXT-X-ENDLIST\n"
        let fixtures = [
            prefix + "#EXT-X-BYTERANGE:188@0\n" + end,
            prefix + "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"audio\",URI=\"audio.m3u8\"\n" + end,
            prefix + "#EXT-X-KEY:METHOD=AES-128,URI=\"k1\"\n#EXTINF:1,\na.ts\n#EXT-X-KEY:METHOD=AES-128,URI=\"k2\"\n" + end,
            prefix + "#EXT-X-KEY:METHOD=AES-128,URI=\"k\"\n#EXTINF:1,\na.ts\n#EXT-X-KEY:METHOD=NONE\n" + end,
            prefix + "#EXT-X-KEY:METHOD=AES-128\n" + end,
            prefix + "#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"k\"\n" + end,
            prefix + "#EXT-X-KEY:METHOD=AES-128,URI=\"k\",KEYFORMATVERSIONS=\"2\"\n" + end,
            prefix + "#EXT-X-KEY:METHOD=AES-128,URI=\"k\"\n#EXT-X-STREAM-INF:BANDWIDTH=10\nchild.m3u8\n",
            prefix + "#EXT-X-STREAM-INF:BANDWIDTH=10\n#EXT-X-MAP:URI=\"i.mp4\"\nchild.m3u8\n",
            prefix + "#EXT-X-MAP:URI=\"i1.mp4\"\n#EXTINF:1,\na.m4s\n#EXT-X-MAP:URI=\"i2.mp4\"\n" + end,
            prefix + "#EXT-X-DISCONTINUITY\n" + end,
            prefix + "#EXTINF:1,\na.ts\n",
            "<html>not a manifest</html>"
        ]
        for fixture in fixtures { XCTAssertThrowsError(try HLSPlaylist.parse(fixture, baseURL: base)) }
    }

    func testAES128StandardLibraryRoundTripAndExplicitIVLengthValidation() throws {
        let payload = ts(3), key = Data((0..<16).map(UInt8.init)), iv = HLSCrypto.defaultIV(sequence: 7)
        var encrypted = Data(count: payload.count + 16), moved = 0
        let status = encrypted.withUnsafeMutableBytes { output in
            payload.withUnsafeBytes { input in key.withUnsafeBytes { keyBytes in iv.withUnsafeBytes { ivBytes in
                CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                        keyBytes.baseAddress, key.count, ivBytes.baseAddress, input.baseAddress, payload.count,
                        output.baseAddress, output.count, &moved)
            } } }
        }
        XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
        encrypted = encrypted.prefix(moved)
        XCTAssertEqual(try HLSCrypto.decrypt(encrypted, key: key, iv: iv), payload)
        XCTAssertThrowsError(try HLSCrypto.decrypt(encrypted, key: Data([1]), iv: iv))
        XCTAssertThrowsError(try HLSCrypto.decrypt(encrypted, key: key, iv: Data([1])))
        XCTAssertThrowsError(try HLSPlaylist.parse("#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"key\",IV=0x01\n#EXTINF:1,\na.ts\n#EXT-X-ENDLIST", baseURL: base))
    }
    func testProbeRequiresStrongETagBeforePlanningMultipleResponses() async throws {
        let gate = DownloadRunGuard(recordID: UUID(), token: UUID()), snapshot = context()
        for tag in ["\"stable\"", "W/\"weak\"", ""] {
            DownloadFixtureProtocol.install { _ in
                (206, ["Content-Range": "bytes 0-0/8", "Content-Length": "1", "ETag": tag], Data([0]))
            }
            let result = await DownloadManager.probe(url: base, context: snapshot, runGuard: gate,
                allowsCellularAccess: false, configuration: DownloadFixtureProtocol.configuration)
            XCTAssertNil(result.error)
            XCTAssertEqual(result.supportsRanges, tag == "\"stable\"")
            XCTAssertEqual(result.totalBytes, 8)
        }
        DownloadFixtureProtocol.install { _ in (206, ["Content-Range": "bytes 1-1/8", "ETag": "\"stable\""], Data([0])) }
        let invalid = await DownloadManager.probe(url: base, context: snapshot, runGuard: gate,
            allowsCellularAccess: false, configuration: DownloadFixtureProtocol.configuration)
        XCTAssertNotNil(invalid.error)
    }

    func testEncryptedHLSPipelineScopesMasterChildKeyAndSegments() async throws {
        let payload = ts(4), key = Data((0..<16).map(UInt8.init)), iv = HLSCrypto.defaultIV(sequence: 7)
        var ciphertext = Data(count: payload.count + 16), moved = 0
        let status = ciphertext.withUnsafeMutableBytes { output in
            payload.withUnsafeBytes { input in key.withUnsafeBytes { keyBytes in iv.withUnsafeBytes { ivBytes in
                CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                        keyBytes.baseAddress, key.count, ivBytes.baseAddress, input.baseAddress, payload.count,
                        output.baseAddress, output.count, &moved)
            } } }
        }
        XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
        ciphertext = ciphertext.prefix(moved)
        let encrypted = ciphertext, ledger = RequestLedger(), epoch = UUID(), origin = "https://media.fixture.invalid:443"
        let snapshot = DownloadRequestContext(sourcePageURL: nil,
            headers: [.init(name: "Authorization", value: "Bearer fixture", allowedOrigins: [origin]), .init(name: "User-Agent", value: "Fixture/2")],
            cookies: [.init(name: "auth", value: "fixture", domain: "fixture.invalid", isSecure: true, isHTTPOnly: true, isHostOnly: false)],
            credentialGeneration: epoch, cookieAllowedOrigins: [origin])
        DownloadFixtureProtocol.install { request in
            ledger.append(request)
            switch request.url!.path {
            case "/master.m3u8": return (200, [:], Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=10\nchild.m3u8\n".utf8))
            case "/child.m3u8":
                return (200, [:], Data("#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:7\n#EXT-X-KEY:METHOD=AES-128,URI=\"https://keys.fixture.invalid/key\"\n#EXTINF:1,\na.ts\n#EXT-X-ENDLIST\n".utf8))
            case "/key": return (200, [:], key)
            case "/a.ts": return (200, [:], encrypted)
            default: return (404, [:], Data())
            }
        }
        let id = UUID()
        let output = try await engine().download(recordID: id, playlistURL: base, context: snapshot,
            runGuard: DownloadRunGuard(recordID: id, token: UUID()))
        XCTAssertEqual(output.fileExtension, "ts")
        XCTAssertEqual(try Data(contentsOf: output.url), payload)
        XCTAssertEqual(Set(ledger.requests.compactMap { $0.url?.path }), Set(["/master.m3u8", "/child.m3u8", "/key", "/a.ts"]))
        for request in ledger.requests {
            if request.url?.host == "keys.fixture.invalid" {
                XCTAssertNil(request.value(forHTTPHeaderField: "Cookie")); XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            } else {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "auth=fixture")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Fixture/2")
        }
    }

    func testFragmentedMP4InitializationAndSegmentContainerContract() async throws {
        func box(_ type: String, _ payload: Data = Data()) -> Data {
            let length = UInt32(payload.count + 8)
            return Data([UInt8(length >> 24), UInt8((length >> 16) & 255), UInt8((length >> 8) & 255), UInt8(length & 255)]) + Data(type.utf8) + payload
        }
        let initialization = box("ftyp", Data("iso6".utf8) + Data(repeating: 0, count: 4)) + box("moov")
        let segment = box("moof") + box("mdat", Data([1, 2, 3, 4]))
        let ledger = RequestLedger()
        DownloadFixtureProtocol.install { request in
            ledger.append(request)
            switch request.url!.path {
            case "/master.m3u8": return (200, [:], Data("#EXTM3U\n#EXT-X-MAP:URI=\"init.mp4\"\n#EXTINF:1,\na.m4s\n#EXT-X-ENDLIST\n".utf8))
            case "/init.mp4": return (200, [:], initialization)
            case "/a.m4s": return (200, [:], segment)
            default: return (404, [:], Data())
            }
        }
        let id = UUID()
        let output = try await engine().download(recordID: id, playlistURL: base, context: context(),
            runGuard: DownloadRunGuard(recordID: id, token: UUID()))
        XCTAssertEqual(output.fileExtension, "mp4")
        XCTAssertEqual(try Data(contentsOf: output.url), initialization + segment)
        XCTAssertEqual(Set(ledger.requests.compactMap { $0.url?.path }), Set(["/master.m3u8", "/init.mp4", "/a.m4s"]))
        XCTAssertThrowsError(try HLSMediaValidation.validate(Data("<html>bad init</html>".utf8), initialization: true, fragmented: true))
    }

}
