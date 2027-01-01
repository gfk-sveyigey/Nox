import Foundation
import NoxCore


// MARK: - m3u8 清单

struct HLSPlaylist {
    struct Variant {
        let url: URL
        let bandwidth: Int
        let resolution: String?
    }

    struct Segment {
        let url: URL
        /// media sequence：未显式给出 IV 时，它就是 IV 的来源
        let sequence: Int
    }

    var isMaster = false
    var isLive = false
    var variants: [Variant] = []
    var segments: [Segment] = []
    var initSegmentURL: URL?
    var isEncrypted = false
    var keyMethod: String?
    var keyURL: URL?
    var keyIV: Data?
    var totalDuration: Double = 0

    static func parse(_ text: String, baseURL: URL) throws -> HLSPlaylist {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard lines.first(where: { !$0.isEmpty }) == "#EXTM3U" else { throw DownloadRequestError.invalidMedia }
        var result = HLSPlaylist()
        var pendingVariant: (Int, String?)?
        var duration: Double?
        var sequence = 0
        var hasEnd = false
        var keyDefinition: String?
        var mapDefinition: String?
        let safeTags = ["#EXTM3U", "#EXT-X-VERSION:", "#EXT-X-TARGETDURATION:", "#EXT-X-PLAYLIST-TYPE:",
                        "#EXT-X-INDEPENDENT-SEGMENTS", "#EXT-X-PROGRAM-DATE-TIME:", "#EXT-X-ALLOW-CACHE:", "#EXT-X-BITRATE:"]
        func url(_ value: String) throws -> URL {
            guard let resolved = URL(string: value, relativeTo: baseURL)?.absoluteURL,
                  DownloadRequestContext.origin(of: resolved) != nil else { throw DownloadRequestError.invalidURL }
            return resolved
        }
        for raw in lines where !raw.isEmpty {
            if hasEnd {
                if raw.hasPrefix("#"), !raw.hasPrefix("#EXT") { continue }
                throw DownloadRequestError.unsupportedManifest("data after ENDLIST")
            }
            if raw.hasPrefix("#EXT-X-STREAM-INF:") {
                guard pendingVariant == nil, result.segments.isEmpty, duration == nil, keyDefinition == nil, mapDefinition == nil else { throw ParserError.invalidManifest }
                for name in ["AUDIO", "VIDEO", "SUBTITLES"] where attribute(name, in: String(raw.dropFirst(18))) != nil {
                    throw DownloadRequestError.unsupportedManifest("external rendition " + name)
                }
                let info = String(raw.dropFirst("#EXT-X-STREAM-INF:".count))
                guard let bandwidth = attribute("BANDWIDTH", in: info).flatMap(Int.init), bandwidth > 0 else { throw ParserError.invalidManifest }
                pendingVariant = (bandwidth, attribute("RESOLUTION", in: info)); result.isMaster = true
            } else if raw.hasPrefix("#EXT-X-KEY:") {
                guard result.segments.isEmpty, !result.isMaster else { throw DownloadRequestError.unsupportedManifest("key rotation or mixed encryption") }
                let info = String(raw.dropFirst("#EXT-X-KEY:".count))
                guard keyDefinition == nil || keyDefinition == info else { throw DownloadRequestError.unsupportedManifest("key rotation") }
                keyDefinition = info
                let method = attribute("METHOD", in: info)?.uppercased() ?? ""
                guard method == "NONE" || method == "AES-128" else { throw HLSDownloaderError.unsupportedEncryption(method) }
                guard attribute("KEYFORMAT", in: info).map({ $0 == "identity" }) ?? true else {
                    throw DownloadRequestError.unsupportedManifest("KEYFORMAT")
                }
                guard attribute("KEYFORMATVERSIONS", in: info).map({ $0 == "1" }) ?? true else {
                    throw DownloadRequestError.unsupportedManifest("KEYFORMATVERSIONS")
                }
                if method == "NONE", attribute("URI", in: info) != nil || attribute("IV", in: info) != nil {
                    throw ParserError.invalidManifest
                }
                if method == "AES-128" {
                    guard let uri = attribute("URI", in: info) else { throw ParserError.invalidManifest }
                    result.keyURL = try url(uri); result.isEncrypted = true; result.keyMethod = method
                    if let rawIV = attribute("IV", in: info) {
                        guard let iv = hexToData(rawIV), iv.count == 16 else { throw ParserError.invalidManifest }
                        result.keyIV = iv
                    }
                }
            } else if raw.hasPrefix("#EXT-X-MAP:") {
                let info = String(raw.dropFirst("#EXT-X-MAP:".count))
                guard !result.isMaster, result.segments.isEmpty, mapDefinition == nil || mapDefinition == info,
                      attribute("BYTERANGE", in: info) == nil, let uri = attribute("URI", in: info) else {
                    throw DownloadRequestError.unsupportedManifest("MAP rotation or range")
                }
                mapDefinition = info; result.initSegmentURL = try url(uri)
            } else if raw.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                guard !result.isMaster, result.segments.isEmpty, let parsed = Int(raw.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)), parsed >= 0 else { throw ParserError.invalidManifest }
                sequence = parsed
            } else if raw.hasPrefix("#EXTINF:") {
                guard duration == nil, !result.isMaster,
                      let value = Double(raw.dropFirst(8).split(separator: ",").first ?? ""), value.isFinite, value > 0 else {
                    throw ParserError.invalidManifest
                }
                duration = value
            } else if raw == "#EXT-X-ENDLIST" {
                guard !result.isMaster, pendingVariant == nil, duration == nil else { throw ParserError.invalidManifest }
                hasEnd = true
            } else if raw.hasPrefix("#EXT-X-") && !safeTags.contains(where: raw.hasPrefix) {
                // No silently ignored BYTERANGE, alternate audio, discontinuity, GAP, LL-HLS or future tag.
                throw DownloadRequestError.unsupportedManifest(String(raw.split(separator: ":").first ?? "tag"))
            } else if raw.hasPrefix("#") { continue }
            else if let variant = pendingVariant {
                result.variants.append(Variant(url: try url(raw), bandwidth: variant.0, resolution: variant.1)); pendingVariant = nil
            } else {
                guard let value = duration, !result.isMaster, sequence < Int.max else { throw ParserError.invalidManifest }
                result.segments.append(Segment(url: try url(raw), sequence: sequence))
                result.totalDuration += value; sequence += 1; duration = nil
            }
        }
        guard pendingVariant == nil, duration == nil else { throw ParserError.invalidManifest }
        if result.isMaster {
            guard !result.variants.isEmpty else { throw ParserError.invalidManifest }
        } else {
            guard !result.segments.isEmpty else { throw ParserError.noVideoVariants }
            result.isLive = !hasEnd
            guard !result.isLive else { throw HLSDownloaderError.liveStreamUnsupported }
            if result.isEncrypted && result.initSegmentURL != nil {
                throw DownloadRequestError.unsupportedManifest("encrypted fMP4 initialization")
            }
        }
        return result
    }

    /// 解析 `KEY=VALUE`，忽略引号内的逗号（`CODECS="avc1,mp4a"` 这类值必需）
    static func attribute(_ name: String, in line: String) -> String? {
        var parts: [String] = []
        var current = ""
        var insideQuotes = false

        for character in line {
            if character == "\"" {
                insideQuotes.toggle()
                current.append(character)
                continue
            }

            if character == "," && !insideQuotes {
                parts.append(current)
                current = ""
                continue
            }

            current.append(character)
        }
        parts.append(current)

        let prefix = name + "="

        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix(prefix) else { continue }

            return String(trimmed.dropFirst(prefix.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }

        return nil
    }

    static func hexToData(_ hex: String) -> Data? {
        var value = hex.lowercased()
        if value.hasPrefix("0x") { value = String(value.dropFirst(2)) }

        guard !value.isEmpty, value.count % 2 == 0 else { return nil }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(value.count / 2)

        var index = value.startIndex

        while index < value.endIndex {
            let next = value.index(index, offsetBy: 2)
            guard let byte = UInt8(value[index..<next], radix: 16) else { return nil }

            bytes.append(byte)
            index = next
        }

        return Data(bytes)
    }
}

// MARK: - AES-128-CBC（对应脚本 AES.decryptCBC）

