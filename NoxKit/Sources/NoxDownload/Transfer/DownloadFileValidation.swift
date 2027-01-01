import Foundation
import NoxCore

enum DownloadFileValidation {
    static func validate(_ url: URL, record: DownloadRecord) throws {
        guard DownloadStorage.fileSize(at: url) > 0 else { throw DownloadRequestError.invalidMedia }
        if record.metadata?.isWebpageDownload == true { return }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let data = try input.read(upToCount: 1024) ?? Data()
        let prefix = String(decoding: data.prefix(256), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if record.metadata?.allowsHTMLResponse != true,
           prefix.hasPrefix("<!doctype") || prefix.hasPrefix("<html") || prefix.hasPrefix("<?xml") || prefix.hasPrefix("{\"") {
            throw DownloadRequestError.invalidMedia
        }
        let bytes = [UInt8](data)
        switch record.format.lowercased() {
        case "mp4", "m4a", "mov":
            guard bytes.count >= 8, bytes[4..<8].elementsEqual("ftyp".utf8) else { throw DownloadRequestError.invalidMedia }
        case "webm", "mkv":
            guard data.starts(with: [0x1a, 0x45, 0xdf, 0xa3]) else { throw DownloadRequestError.invalidMedia }
        default: break
        }
    }
}
