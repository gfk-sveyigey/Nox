import Foundation
import NoxCore

enum HLSMediaValidation {
    /// A deliberately narrow container contract. Nonempty HTML/JSON/arbitrary 200 bodies are not media.
    static func validate(_ data: Data, initialization: Bool, fragmented: Bool) throws {
        guard !data.isEmpty else { throw DownloadRequestError.invalidMedia }
        let bytes = [UInt8](data)
        if !initialization && !fragmented {
            guard bytes.count >= 188 * 3, bytes.count % 188 == 0 else {
                throw DownloadRequestError.invalidMedia
            }
            for packetOffset in stride(from: 0, to: bytes.count, by: 188) {
                guard bytes[packetOffset] == 0x47 else { throw DownloadRequestError.invalidMedia }
                let transportError: UInt8 = bytes[packetOffset + 1] & 0x80
                guard transportError == 0 else { throw DownloadRequestError.invalidMedia }
                let adaptationControl: UInt8 = bytes[packetOffset + 3] & 0x30
                guard adaptationControl != 0 else { throw DownloadRequestError.invalidMedia }
                let scramblingControl: UInt8 = bytes[packetOffset + 3] & 0xc0
                guard scramblingControl == 0 else { throw DownloadRequestError.invalidMedia }
            }
            return
        }
        var offset = 0
        var types = Set<String>()
        let allowed: Set<String> = ["ftyp", "moov", "moof", "mdat", "styp", "sidx", "emsg", "free", "skip", "prft"]
        while offset < bytes.count {
            guard bytes.count - offset >= 8 else { throw DownloadRequestError.invalidMedia }
            let length = bytes[offset..<(offset + 4)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            guard length >= 8, length <= UInt64(bytes.count - offset) else { throw DownloadRequestError.invalidMedia }
            let type = String(bytes: bytes[(offset + 4)..<(offset + 8)], encoding: .ascii) ?? ""
            guard allowed.contains(type) else { throw DownloadRequestError.invalidMedia }
            types.insert(type); offset += Int(length)
        }
        guard initialization ? (types.contains("ftyp") && types.contains("moov")) :
            (types.contains("moof") && types.contains("mdat")) else { throw DownloadRequestError.invalidMedia }
    }
}
