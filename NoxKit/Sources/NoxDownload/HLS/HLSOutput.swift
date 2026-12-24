import AVFoundation
import Foundation
import NoxCore
import UIKit

/// The staged file may have a legacy name for merge checkpoint compatibility.
struct HLSOutput {
    let url: URL
    let fileExtension: String

    static func prepare(_ merged: URL) async throws -> Self {
        try Task.checkCancellation()
        let file = try FileHandle(forReadingFrom: merged)
        defer { try? file.close() }
        let header = try file.read(upToCount: 1024) ?? Data()
        let fileExtension = containerExtension(header: header)
        let original = Self(url: merged, fileExtension: fileExtension)
        guard fileExtension == "ts" else { return original }

        return try await exportInForeground(original)
    }

    @MainActor
    private static func exportInForeground(_ original: Self) async throws -> Self {
        // Continued processing keeps Nox running, but does not guarantee that
        // AVFoundation will finish an export in the background.
        guard UIApplication.shared.applicationState == .active else {
            LogStore.shared.info("[hls.output] MP4 export skipped outside foreground; saving TS")
            return original
        }
        let merged = original.url

        // Give AVFoundation the actual input extension without copying the video.
        // Use distinct paths so a cancelled attempt cannot publish a partial output.
        let base = merged.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        let input = base.appendingPathExtension("ts")
        let output = base.appendingPathExtension("mp4")
        let manager = FileManager.default
        var exported = false
        defer {
            try? manager.removeItem(at: input)
            if !exported { try? manager.removeItem(at: output) }
        }

        do {
            try manager.linkItem(at: merged, to: input)
        } catch {
            try Task.checkCancellation()
            return original
        }

        let asset = AVURLAsset(url: input)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough),
              session.supportedFileTypes.contains(.mp4) else {
            try Task.checkCancellation()
            return original
        }

        session.outputURL = output
        session.outputFileType = .mp4
        let observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            session.cancelExport()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        try Task.checkCancellation()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                session.exportAsynchronously { continuation.resume() }
                if Task.isCancelled { session.cancelExport() }
            }
        } onCancel: {
            session.cancelExport()
        }
        try Task.checkCancellation()

        guard session.status == .completed, DownloadStorage.fileSize(at: output) > 0 else {
            LogStore.shared.info("[hls.output] MP4 export did not complete; saving TS")
            return original
        }
        exported = true
        return Self(url: output, fileExtension: "mp4")
    }

    static func containerExtension(header: Data) -> String {
        let bytes = Array(header)
        // HLS MPEG-TS uses 188-byte packets with a sync byte at each packet boundary.
        if bytes.count > 376, bytes[0] == 0x47, bytes[188] == 0x47, bytes[376] == 0x47 {
            return "ts"
        }
        if bytes.count >= 8, bytes[4..<8].elementsEqual("ftyp".utf8) {
            return "mp4"
        }
        return "bin"
    }
}
