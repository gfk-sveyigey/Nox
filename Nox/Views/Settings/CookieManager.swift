import SwiftUI
import UIKit
import WebKit
import NoxCore
import NoxKeepAlive
import NoxParsing
import NoxDownload
import NoxState

@MainActor
enum CookieManager {
    static var revokeDownloadCredentials: (() -> Bool)?
    struct Group: Identifiable {
        let domain: String
        let count: Int

        var id: String { domain }
    }

    /// 读取全部 Cookie，按站点域名归组（去掉前导点，`.a.com` 与 `a.com` 归为一组）。
    static func groups() async -> [Group] {
        let cookies = await allCookies()
        var counts: [String: Int] = [:]

        for cookie in cookies {
            counts[displayDomain(cookie.domain), default: 0] += 1
        }

        return counts
            .map { Group(domain: $0.key, count: $0.value) }
            .sorted { $0.domain < $1.domain }
    }

    /// 某个站点下的全部 Cookie。
    static func cookies(for domain: String) async -> [HTTPCookie] {
        await allCookies()
            .filter { displayDomain($0.domain) == domain }
            .sorted { lhs, rhs in
                if lhs.name == rhs.name { return lhs.path < rhs.path }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
    }

    @discardableResult
    static func delete(domain: String) async -> Bool {
        await delete(domains: [domain])
    }

    @discardableResult
    static func delete(domains: Set<String>) async -> Bool {
        await clearing {
            let cookies = await allCookies().filter { domains.contains(displayDomain($0.domain)) }
            for cookie in cookies { await deleteFromStore(cookie) }
        }
    }

    @discardableResult
    static func delete(cookie: HTTPCookie) async -> Bool {
        await clearing { await deleteFromStore(cookie) }
    }

    @discardableResult
    static func clearAll() async -> Bool {
        await clearing {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                WKWebsiteDataStore.default().removeData(ofTypes: [WKWebsiteDataTypeCookies], modifiedSince: .distantPast) {
                    continuation.resume()
                }
            }
        }
    }

    private static func clearing(_ operation: () async -> Void) async -> Bool {
        let clearance = CredentialCaptureFence.shared.beginClearing()
        defer { CredentialCaptureFence.shared.endClearing(clearance) }
        // No await between closing the capture gate and synchronous persisted revocation.
        guard let revokeDownloadCredentials, revokeDownloadCredentials() else { return false }
        await operation()
        return true
    }

    private static func deleteFromStore(_ cookie: HTTPCookie) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            WKWebsiteDataStore.default().httpCookieStore.delete(cookie) { continuation.resume() }
        }
    }

    static func allCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }

    static func displayDomain(_ domain: String) -> String {
        var value = domain
        while value.hasPrefix(".") { value.removeFirst() }
        return value.isEmpty ? domain : value
    }
}

/// 「Cookie 管理」二级页：按站点列出已保存的 Cookie，可单独删除或整体清空。
