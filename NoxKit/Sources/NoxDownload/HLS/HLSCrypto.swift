import Foundation
import CommonCrypto
import NoxCore

enum HLSCrypto {
    enum Failure: LocalizedError {
        case badKeyLength(Int)
        case badIVLength(Int)
        case cryptFailed(Int32)

        var errorDescription: String? {
            switch self {
            case .badKeyLength(let count):
                return String(format: L("HLS 密钥长度错误：%d"), count)
            case .badIVLength(let count):
                return String(format: L("Invalid HLS IV length: %d"), count)
            case .cryptFailed(let status):
                return String(format: L("HLS 解密失败（%d）"), status)
            }
        }
    }

    /// AES-128-CBC + PKCS#7。HLS 的分片正是这个组合。
    static func decrypt(_ data: Data, key: Data, iv: Data) throws -> Data {
        guard key.count == kCCKeySizeAES128 else { throw Failure.badKeyLength(key.count) }
        guard !data.isEmpty else { return data }

        guard iv.count == kCCBlockSizeAES128 else { throw Failure.badIVLength(iv.count) }
        let ivBytes = iv

        var output = Data(count: data.count + kCCBlockSizeAES128)
        var moved = 0

        let status: CCCryptorStatus = output.withUnsafeMutableBytes { outputBuffer in
            data.withUnsafeBytes { inputBuffer in
                key.withUnsafeBytes { keyBuffer in
                    ivBytes.withUnsafeBytes { ivBuffer in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBuffer.baseAddress, key.count,
                            ivBuffer.baseAddress,
                            inputBuffer.baseAddress, data.count,
                            outputBuffer.baseAddress, outputBuffer.count,
                            &moved
                        )
                    }
                }
            }
        }

        guard status == kCCSuccess else { throw Failure.cryptFailed(status) }

        return output.prefix(moved)
    }

    /// 清单未显式给出 IV 时，用「分片序号」左补零成 16 字节大端。
    ///
    /// 注意：这里用的是 `EXT-X-MEDIA-SEQUENCE + 相对下标`，而不是数组下标 ——
    /// 带 `#EXT-X-MEDIA-SEQUENCE` 的流（直播、部分点播）两者不同，
    /// 用下标解出来的画面会花屏。
    static func defaultIV(sequence: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        let value = UInt64(truncatingIfNeeded: sequence).bigEndian

        withUnsafeBytes(of: value) { raw in
            for (offset, byte) in raw.enumerated() {
                bytes[8 + offset] = byte
            }
        }

        return Data(bytes)
    }
}

// MARK: - 下载器

enum HLSDownloaderError: LocalizedError {
    case liveStreamUnsupported
    case unsupportedEncryption(String)

    var errorDescription: String? {
        switch self {
        case .liveStreamUnsupported:
            return L("这是直播流（没有结束标记），无法合并为文件。")
        case .unsupportedEncryption(let method):
            return String(format: L("不支持的加密方式：%@"), method)
        }
    }
}

/// m3u8 → 分片并发下载 → AES-128 解密 → 顺序合并。
///
/// 取消同时撤回 run 的写盘权限；分片先验证再原子落盘。
/// 没有逐资源的不可变版本证明时，跨 run 清空缓存并重新抓取，不复用旧分片。
