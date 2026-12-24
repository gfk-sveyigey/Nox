import Foundation
import CryptoKit

/// 内置资源、本地存储和导出共用的加密格式。
enum PluginCipher {
    // Base64、nonce、认证标签及格式头的额外空间。
    static let maxFileBytes = ((PluginPackage.maxFileBytes + 28 + 2) / 3) * 4 + 6

    static let encryptedMagic = Data("NXPX1\n".utf8)
    // Shared only so an exported plugin can be imported on another Nox device.
    // 用于兼容已有交换格式，不是设备专属密钥。
    static let pluginKey = SymmetricKey(data: Data("NoxPluginExchangeKey-2026-32byte".utf8))

    static func encrypt(_ plain: Data) throws -> Data {
        let box = try AES.GCM.seal(plain, using: pluginKey)
        guard let combined = box.combined else { throw PluginError.invalidSource("插件加密失败") }
        return encryptedMagic + combined.base64EncodedData()
    }

    static func decrypt(_ data: Data) throws -> Data {
        guard data.starts(with: encryptedMagic) else {
            throw PluginError.invalidHeader
        }
        let encoded = data.dropFirst(encryptedMagic.count)
        guard let combined = Data(base64Encoded: encoded) else {
            throw PluginError.invalidHeader
        }
        do {
            return try AES.GCM.open(AES.GCM.SealedBox(combined: combined), using: pluginKey)
        } catch {
            throw PluginError.invalidHeader
        }
    }

}
