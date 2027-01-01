import Foundation
import XCTest
@testable import NoxParsing
import NoxCore

@MainActor
final class TestGate<Value> {
    private var continuation: CheckedContinuation<Value, Never>?
    private var value: Value?
    var isOpen: Bool { value != nil }
    var onOpen: (() -> Void)?
    func wait() async -> Value {
        if let value { return value }
        return await withCheckedContinuation { continuation = $0 }
    }
    func open(_ value: Value) {
        self.value = value
        onOpen?()
        continuation?.resume(returning: value)
        continuation = nil
    }
}

@MainActor
final class SyntheticPage: WebPageContext {
    var pageURL: URL? = URL(string: "https://allowed.test/watch")!
    var userAgent: String? = "Nox synthetic test"
    var isValid = true
    var cookieReads: [URL] = []
    var evalBody: ((String) async throws -> Any?)?
    func evaluate(_ script: String) async throws -> Any? { try await evaluateAsync(script, arguments: [:]) }
    func evaluateAsync(_ body: String, arguments: [String: Any]) async throws -> Any? {
        try await validate()
        let value = try await evalBody?(body)
        try await validate()
        return value
    }
    func cookieHeader(matching url: URL?) async -> String? {
        guard isValid, let url else { return nil }
        cookieReads.append(url)
        return "synthetic=placeholder"
    }
    func documentTitle() async -> String? { "Synthetic page" }
}

func syntheticManifest(id: String = "test.synthetic", version: String = "1.0", permissions: [String] = [],
                       network: [String] = ["allowed.test"]) throws -> PluginManifest {
    let data = try JSONSerialization.data(withJSONObject: [
        "apiVersion": 1, "id": id, "name": "Synthetic", "version": version,
        "match": ["hosts": ["allowed.test"]], "permissions": permissions, "network": network
    ])
    let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)
    try manifest.validate()
    return manifest
}

func syntheticPluginData(id: String = "test.synthetic", version: String = "1.0", permissions: [String] = []) throws -> Data {
    let header = try JSONSerialization.data(withJSONObject: [
        "apiVersion": 1, "id": id, "name": "Synthetic", "version": version,
        "match": ["hosts": ["allowed.test"]], "permissions": permissions, "network": ["allowed.test"]
    ])
    let text = "/* ==NoxPlugin==\n" + String(decoding: header, as: UTF8.self) + "\n==NoxPlugin== */\n" +
        "Nox.register({parse:function(){return {variants:[{url:'https://allowed.test/file.mp4',format:'mp4'}]};}});"
    return try PluginCipher.encrypt(Data(text.utf8))
}

@MainActor
extension XCTestCase {
    func awaitOpen(_ gate: TestGate<Void>, timeout: TimeInterval = 5) async {
        if gate.isOpen { return }
        let opened = expectation(description: "controlled asynchronous operation entered")
        gate.onOpen = { opened.fulfill() }
        await fulfillment(of: [opened], timeout: timeout)
        gate.onOpen = nil
    }
}
