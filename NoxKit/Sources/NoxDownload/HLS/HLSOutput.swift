import Foundation
import NoxCore

struct HLSOutput {
    let url: URL
    let fileExtension: String
    static func prepare(_ merged: URL) async throws -> Self {
        try Task.checkCancellation()
        let file = try FileHandle(forReadingFrom: merged)
        defer { try? file.close() }
        let header = try file.read(upToCount: 1024) ?? Data()
        let ext = containerExtension(header: header)
        guard ext != "bin", DownloadStorage.fileSize(at: merged) > 0 else { throw DownloadRequestError.invalidMedia }
        // Keep verified TS as TS. An asynchronous AV export cannot share the checkpoint commit path.
        return Self(url: merged, fileExtension: ext)
    }
    static func containerExtension(header: Data) -> String {
        let bytes = [UInt8](header)
        if bytes.count > 376, bytes[0] == 0x47, bytes[188] == 0x47, bytes[376] == 0x47 { return "ts" }
        if bytes.count >= 8, bytes[4..<8].elementsEqual("ftyp".utf8) { return "mp4" }
        return "bin"
    }
}
