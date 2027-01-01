import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import UIKit
import NoxCore

/// Public sample-buffer PiP with visible generated download status. System
/// controls, window size and coexistence with other apps remain system-owned.
@MainActor
final class PictureInPictureKeepAlive: NSObject, KeepAliveStrategy {
    let name = L("画中画 (PiP)")
    private(set) var isActive = false
    private(set) var isStarting = false
    var onInterruption: (() -> Void)?
    var onDidStart: (() -> Void)?
    var onStartFailure: (() -> Void)?
    var onLog: ((String) -> Void)?
    var verboseLogging = false
    var coexistenceFallback: PiPCoexistenceFallback = .keepAlive
    var windowHeight: Double = NoxDefaults.defaultPiPWindowHeight

    private var controller: AVPictureInPictureController?
    private var hostView: UIView?
    private let displayLayer = AVSampleBufferDisplayLayer()
    private var startTask: Task<Void, Never>?
    private var frameTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    private var isStoppingSelf = false
    private var hasRequestedStart = false
    private var progress: Double = 0
    private var paused = false
    private var suspensionObservation: NSKeyValueObservation?

    var isDisplaying: Bool {
        controller?.isPictureInPictureActive == true && controller?.isPictureInPictureSuspended != true
    }
    var isLive: Bool { isActive && isDisplaying && !isStoppingSelf }

    func prepare() {
        do { try makeInfrastructureIfNeeded() }
        catch { onLog?("public PiP prepare failed: \(error.localizedDescription)") }
    }

    func start() throws {
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            throw KeepAliveError.unsupported(name)
        }
        // There is no public cross-app PiP protection API. Honor the persisted
        // user's choice instead of claiming an internal workaround is installed.
        guard coexistenceFallback == .keepAlive else {
            throw KeepAliveError.coexistenceUnavailable(name)
        }
        guard UIApplication.shared.applicationState == .active else { throw KeepAliveError.unavailable(name) }
        try makeInfrastructureIfNeeded()
        guard let controller else { throw KeepAliveError.unavailable(name) }
        guard !isLive else { onDidStart?(); return }
        guard !isStarting else { return }
        stopTask?.cancel()
        stopTask = nil
        isActive = true
        isStarting = true
        paused = false
        hostView?.isHidden = false
        renderFrame()
        startFrames()
        onLog?("public PiP start requested; other apps and controls are managed by iOS")
        startTask = Task { @MainActor [weak self, weak controller] in
            // A bounded wait covers both readiness and a start request with no
            // delegate response; pending never counts as running.
            var requested = false
            for _ in 0..<100 {
                guard let self, let controller, !Task.isCancelled, self.isStarting else { return }
                if self.isStoppingSelf {
                    // A preceding stop may still have callbacks in flight.
                    // Do not relabel its old visible window as this attempt.
                    if controller.isPictureInPictureActive { controller.stopPictureInPicture() }
                } else if !requested, UIApplication.shared.applicationState == .active,
                   controller.isPictureInPicturePossible {
                    requested = true
                    self.hasRequestedStart = true
                    controller.startPictureInPicture()
                }
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
            self?.failStart("public PiP start timed out")
        }
    }

    func stop() {
        isStoppingSelf = isStoppingSelf || hasRequestedStart || controller?.isPictureInPictureActive == true
        isActive = false
        isStarting = false
        startTask?.cancel()
        startTask = nil
        frameTask?.cancel()
        frameTask = nil
        hostView?.isHidden = true
        controller?.stopPictureInPicture()
        stopTask?.cancel()
        stopTask = Task { @MainActor [weak self] in
            for _ in 0..<3 {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, !self.isActive else { return }
                if self.isDisplaying { self.controller?.stopPictureInPicture() }
            }
            if let self, self.isDisplaying, !self.isActive {
                self.onLog?("public PiP stop requested; system window still visible after bounded retry")
            }
        }
    }

    func invalidate() {
        stop()
        stopTask?.cancel()
        stopTask = nil
        controller?.delegate = nil
        suspensionObservation?.invalidate()
        suspensionObservation = nil
        controller = nil
        hasRequestedStart = false
        isStoppingSelf = false
        displayLayer.controlTimebase = nil
        displayLayer.removeFromSuperlayer()
        hostView?.removeFromSuperview()
        hostView = nil
    }

    func updateProgress(_ value: Double) {
        progress = value.isFinite ? min(max(value, 0), 1) : 0
        if isActive { renderFrame() }
    }

    private func makeInfrastructureIfNeeded() throws {
        if controller != nil, hostView?.window != nil { return }
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .filter({ $0.activationState == .foregroundActive })
            .flatMap(\.windows).first(where: \.isKeyWindow) else { throw KeepAliveError.unavailable(name) }
        controller?.delegate = nil
        controller?.stopPictureInPicture()
        suspensionObservation?.invalidate()
        var timebase: CMTimebase?
        guard CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &timebase
        ) == noErr, let timebase else { throw KeepAliveError.unavailable(name) }
        CMTimebaseSetTime(timebase, time: .zero)
        CMTimebaseSetRate(timebase, rate: 1)
        displayLayer.controlTimebase = timebase
        isStoppingSelf = false
        hasRequestedStart = false
        hostView?.removeFromSuperview()
        let view = UIView(frame: CGRect(x: 12, y: window.safeAreaInsets.top + 12, width: 160, height: 90))
        view.isUserInteractionEnabled = false
        view.backgroundColor = .black
        view.layer.cornerRadius = 10
        view.clipsToBounds = true
        displayLayer.frame = view.bounds
        displayLayer.videoGravity = .resizeAspect
        view.layer.addSublayer(displayLayer)
        window.addSubview(view)
        hostView = view
        renderFrame()
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer, playbackDelegate: self
        )
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        pip.requiresLinearPlayback = true
        pip.canStartPictureInPictureAutomaticallyFromInline = false
        controller = pip
        suspensionObservation = pip.observe(\.isPictureInPictureSuspended, options: [.new]) { [weak self, weak pip] _, change in
            guard change.newValue == true else { return }
            Task { @MainActor in
                guard let self, let pip, self.controller === pip, self.isActive else { return }
                self.stop()
                self.onInterruption?()
            }
        }
        view.isHidden = true
    }

    private func startFrames() {
        frameTask?.cancel()
        frameTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.isActive else { return }
                self.renderFrame()
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private func renderFrame() {
        let width = 640, height = 360
        var image: CVPixelBuffer?
        let attributes = [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32ARGB, attributes, &image) == kCVReturnSuccess,
              let image else { return }
        CVPixelBufferLockBaseAddress(image, [])
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(image), width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(image),
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
        ) else { return }
        context.setFillColor(UIColor(red: 0.035, green: 0.045, blue: 0.075, alpha: 1).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        ("Nox" as NSString).draw(at: CGPoint(x: 36, y: 40), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 40), .foregroundColor: UIColor.white])
        let label = "\(Int(progress * 100))% · \(L("正在下载"))"
        (label as NSString).draw(at: CGPoint(x: 36, y: 130), withAttributes: [.font: UIFont.systemFont(ofSize: 32), .foregroundColor: UIColor.white])
        UIColor.darkGray.setFill()
        UIRectFill(CGRect(x: 36, y: 240, width: 568, height: 12))
        UIColor.cyan.setFill()
        UIRectFill(CGRect(x: 36, y: 240, width: CGFloat(568 * progress), height: 12))
        UIGraphicsPopContext()
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &format) == noErr,
              let format else { return }
        let timestamp = displayLayer.controlTimebase.map { CMTimebaseGetTime($0) } ?? .zero
        var timing = CMSampleTimingInfo(duration: CMTime(seconds: 1, preferredTimescale: 600), presentationTimeStamp: timestamp, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
            attachments.first?[kCMSampleAttachmentKey_DisplayImmediately as String] = true
        }
        if displayLayer.status == .failed { displayLayer.flush() }
        if displayLayer.isReadyForMoreMediaData { displayLayer.enqueue(sample) }
    }

    private func failStart(_ message: String) {
        guard isStarting else { return }
        onLog?(message)
        // Reset a controller whose start/stop callback never arrived, so a
        // later explicit foreground retry gets a fresh public controller.
        invalidate()
        onStartFailure?()
    }
}

// These public delegates expose actual system events; no KVC or runtime hooks.
extension PictureInPictureKeepAlive: @preconcurrency AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === self.controller else { controller.stopPictureInPicture(); return }
        guard !isStoppingSelf else { controller.stopPictureInPicture(); return }
        guard isActive else { controller.stopPictureInPicture(); return }
        hasRequestedStart = false
        isStarting = false
        startTask?.cancel()
        startTask = nil
        onLog?("public PiP didStart · displayed=\(controller.isPictureInPictureActive)")
        if isDisplaying { onDidStart?() }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === self.controller else { return }
        hasRequestedStart = false
        guard !isStoppingSelf else {
            isStoppingSelf = false
            hasRequestedStart = false
            return
        }
        stop()
        onLog?("public PiP didStop · interrupted")
        onInterruption?()
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        guard controller === self.controller else { return }
        if isStoppingSelf {
            isStoppingSelf = false
            hasRequestedStart = false
            return
        }
        failStart("public PiP failed: \(error.localizedDescription)")
    }
}

extension PictureInPictureKeepAlive: @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        guard pictureInPictureController === controller else { return }
        paused = !playing
        if !playing, isActive { stop(); onInterruption?() }
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool { paused }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping @Sendable () -> Void) { completionHandler() }
}
