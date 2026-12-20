import AVFoundation
import AVKit
import Combine
import UIKit
import NoxCore

/// Settings-only normal player PiP, kept separate from the transparent keep-alive PiP.
@MainActor
final class VideoPiPTestController: NSObject, ObservableObject {
    @Published private(set) var isPictureInPictureActive = false
    @Published private(set) var isPictureInPictureStarting = false
    @Published private(set) var statusMessage = ""

    private let player = AVQueuePlayer()
    private var playerLooper: AVPlayerLooper?
    private var previewView: PiPTestPreviewView?
    private var pictureInPictureController: AVPictureInPictureController?
    private var startTask: Task<Void, Never>?
    private var startRequested = false

    override init() {
        super.init()
        player.isMuted = true
        player.actionAtItemEnd = .advance

        guard let url = Bundle.main.url(forResource: "PiPTestVideo", withExtension: "mp4") else {
            statusMessage = L("找不到 PiP 测试视频")
            return
        }
        playerLooper = AVPlayerLooper(
            player: player,
            templateItem: AVPlayerItem(url: url)
        )
    }

    func makePreviewView() -> UIView {
        if let previewView { return previewView }
        let view = PiPTestPreviewView()
        view.playerLayer.player = player
        previewView = view
        return view
    }

    func start() {
        guard !isPictureInPictureStarting, !isPictureInPictureActive else { return }
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            statusMessage = L("此设备不支持画中画")
            return
        }
        guard let previewView, previewView.window != nil else {
            statusMessage = L("视频预览尚未就绪，请稍后重试")
            return
        }
        guard playerLooper != nil else {
            statusMessage = L("PiP 测试视频不可用")
            return
        }

        let source = AVPictureInPictureController.ContentSource(playerLayer: previewView.playerLayer)
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        pictureInPictureController = controller

        startRequested = true
        isPictureInPictureStarting = true
        statusMessage = L("正在准备视频画中画…")
        player.play()
        startTask?.cancel()
        startTask = Task { @MainActor [weak self, weak controller] in
            for _ in 0..<40 {
                guard !Task.isCancelled, let self, let controller, self.startRequested else { return }
                if controller.isPictureInPicturePossible {
                    self.startRequested = false
                    controller.startPictureInPicture()
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard let self, self.startRequested else { return }
            self.startRequested = false
            self.isPictureInPictureStarting = false
            self.player.pause()
            self.statusMessage = L("视频画中画暂不可启动")
        }
    }

    func stop() {
        startRequested = false
        isPictureInPictureStarting = false
        startTask?.cancel()
        startTask = nil
        if let controller = pictureInPictureController, controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        } else {
            player.pause()
            statusMessage = L("视频画中画已停止")
        }
    }
}

extension VideoPiPTestController: @preconcurrency AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        isPictureInPictureStarting = false
        isPictureInPictureActive = true
        statusMessage = L("视频画中画已启动")
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        isPictureInPictureStarting = false
        isPictureInPictureActive = false
        player.pause()
        statusMessage = L("视频画中画已停止")
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        isPictureInPictureStarting = false
        isPictureInPictureActive = false
        player.pause()
        statusMessage = L("视频画中画启动失败：\(error.localizedDescription)")
    }
}

@MainActor
private final class PiPTestPreviewView: UIView {
    let playerLayer = AVPlayerLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        layer.addSublayer(playerLayer)
        playerLayer.videoGravity = .resizeAspect
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
    }
}
