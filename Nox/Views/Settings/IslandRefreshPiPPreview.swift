import SwiftUI
import WebKit

/// A computed HTML media stream used only to test whether WebKit PiP refreshes
/// the system's Live Activity / Dynamic Island presentation.
struct IslandRefreshPiPPreview: UIViewRepresentable {
    let videoWidth: Int
    let videoHeight: Double
    let autoCloseDelay: Double
    @Binding var status: String

    func makeCoordinator() -> Coordinator {
        Coordinator(status: $status)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = true
        configuration.userContentController.add(context.coordinator, name: "islandPiP")

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.navigationDelegate = context.coordinator
        context.coordinator.videoWidth = videoWidth
        context.coordinator.videoHeight = videoHeight
        context.coordinator.autoCloseDelay = autoCloseDelay
        webView.loadHTMLString(Self.html, baseURL: nil)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.status = $status
        guard context.coordinator.videoWidth != videoWidth ||
                context.coordinator.videoHeight != videoHeight ||
                context.coordinator.autoCloseDelay != autoCloseDelay else { return }
        context.coordinator.videoWidth = videoWidth
        context.coordinator.videoHeight = videoHeight
        context.coordinator.autoCloseDelay = autoCloseDelay
        context.coordinator.applySettings(to: webView)
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.evaluateJavaScript("window.dispose && window.dispose();")
        webView.stopLoading()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "islandPiP")
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var status: Binding<String>
        var videoWidth = 0
        var videoHeight = 0.0
        var autoCloseDelay = 1.0

        init(status: Binding<String>) {
            self.status = status
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "islandPiP", let value = message.body as? String else { return }
            status.wrappedValue = value
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            applySettings(to: webView)
        }

        func applySettings(to webView: WKWebView) {
            webView.evaluateJavaScript("window.configurePiP && window.configurePiP(\(videoWidth), \(videoHeight), \(autoCloseDelay));")
        }
    }

    private static let html = #"""
    <!doctype html>
    <html>
    <head>
      <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
      <style>
        * { box-sizing: border-box; }
        body { margin: 0; padding: 10px; background: #17191f; color: #f5f6fa;
               font: -apple-system-body; border-radius: 12px; }
        .preview { height: 82px; display: flex; align-items: center; justify-content: center;
                   overflow: hidden; border-radius: 8px; background: #080b12; }
        video { display: block; width: min(100%, 220px); max-height: 76px; object-fit: contain;
                background: #080b12; border-radius: 5px; }
        .buttons { display: flex; gap: 8px; margin-top: 8px; }
        button { border: 0; border-radius: 8px; padding: 8px 10px; color: white;
                 background: #1879d2; font: 600 13px -apple-system, sans-serif; }
        button.stop { color: #e4e7ed; background: #343943; }
      </style>
    </head>
    <body>
      <div class="preview"><video id="pipVideo" muted playsinline autoplay></video></div>
      <div class="buttons">
        <button id="start">启动辅助 PiP</button>
        <button id="stop" class="stop">关闭</button>
      </div>
      <canvas id="source" hidden></canvas>
      <script>
        (() => {
          const canvas = document.getElementById('source');
          const ctx = canvas.getContext('2d');
          const video = document.getElementById('pipVideo');
          const send = value => window.webkit.messageHandlers.islandPiP.postMessage(value);
          let frame = 0;
          let width = 320;
          let height = 180;
          let drawingStarted = false;
          let autoCloseDelay = 1;
          let autoCloseTimer = null;
          let startCheckTimer = null;
          let pipStarted = false;
          let closedAutomatically = false;

          function clearTimers() {
            clearTimeout(autoCloseTimer);
            clearTimeout(startCheckTimer);
            autoCloseTimer = null;
            startCheckTimer = null;
          }

          function closePiP(automatic = false) {
            clearTimers();
            closedAutomatically = automatic;
            try {
              if (video.webkitPresentationMode === 'picture-in-picture') {
                video.webkitSetPresentationMode('inline');
              } else if (document.pictureInPictureElement === video && document.exitPictureInPicture) {
                document.exitPictureInPicture().catch(error => send(`PiP 关闭失败：${String(error)}`));
              }
            } catch (error) {
              send(`PiP 关闭失败：${String(error)}`);
            }
          }

          function didStartPiP() {
            if (pipStarted) return;
            pipStarted = true;
            clearTimers();
            send('辅助 PiP 已启动');
            if (autoCloseDelay === 0) {
              closePiP(true);
            } else {
              autoCloseTimer = setTimeout(() => closePiP(true), autoCloseDelay * 1000);
            }
          }

          function didStopPiP() {
            pipStarted = false;
            clearTimers();
            send(closedAutomatically ? '辅助 PiP 已自动关闭' : '辅助 PiP 已关闭');
            closedAutomatically = false;
          }

          function draw() {
            if (!ctx) return;
            const w = canvas.width;
            const h = canvas.height;
            ctx.fillStyle = '#080b12';
            ctx.fillRect(0, 0, w, h);
            const scale = Math.min(w, h);
            const cx = w * 0.5;
            const cy = h * 0.5;
            const radius = scale * 0.25;
            ctx.lineWidth = Math.max(2, scale * 0.035);
            ctx.strokeStyle = 'rgba(255,255,255,0.2)';
            ctx.beginPath();
            ctx.arc(cx, cy, radius, 0, Math.PI * 2);
            ctx.stroke();
            ctx.strokeStyle = '#51d4ff';
            ctx.lineCap = 'round';
            ctx.beginPath();
            ctx.arc(cx, cy, radius, -Math.PI / 2, -Math.PI / 2 + Math.PI * 2 * ((frame % 90) / 90));
            ctx.stroke();
            ctx.fillStyle = '#f5f6fa';
            ctx.textAlign = 'center';
            ctx.textBaseline = 'middle';
            ctx.font = `600 ${Math.max(10, scale * 0.12)}px -apple-system, sans-serif`;
            ctx.fillText('NOX', cx, cy);
            frame += 1;
            requestAnimationFrame(draw);
          }

          function setVideoSize(w, h) {
            width = Math.max(64, Math.min(1280, Math.round(w)));
            height = Math.max(0.1, Math.min(720, Math.round(h * 10) / 10));
            // Canvas dimensions are integers. Scale both axes to retain fractional aspect ratios.
            const pixelScale = Number.isInteger(height) ? 1 : 10;
            canvas.width = Math.round(width * pixelScale);
            canvas.height = Math.round(height * pixelScale);
            if (!drawingStarted) {
              drawingStarted = true;
              requestAnimationFrame(draw);
            }
            send(`视频源尺寸：${width} × ${height}`);
          }

          setVideoSize(width, height);
          if (typeof canvas.captureStream !== 'function') {
            send('当前 WebKit 不支持生成视频流');
            return;
          }
          video.srcObject = canvas.captureStream(12);
          video.play().catch(() => {});

          video.addEventListener('webkitpresentationmodechanged', () => {
            const mode = video.webkitPresentationMode || 'unknown';
            if (mode === 'picture-in-picture') didStartPiP();
            else if (pipStarted) didStopPiP();
          });
          video.addEventListener('enterpictureinpicture', didStartPiP);
          video.addEventListener('leavepictureinpicture', didStopPiP);

          document.getElementById('start').addEventListener('click', () => {
            if (pipStarted) return;
            clearTimers();
            closedAutomatically = false;
            video.play().catch(error => send(`视频播放失败：${String(error)}`));
            if (typeof video.webkitSetPresentationMode === 'function' &&
                typeof video.webkitSupportsPresentationMode === 'function' &&
                video.webkitSupportsPresentationMode('picture-in-picture')) {
              try {
                send('已请求启动辅助 PiP');
                startCheckTimer = setTimeout(() => {
                  if (video.webkitPresentationMode !== 'picture-in-picture') {
                    send('系统未进入辅助 PiP');
                  }
                }, 3000);
                video.webkitSetPresentationMode('picture-in-picture');
                return;
              } catch (error) {
                clearTimers();
                send(`PiP 启动失败：${String(error)}`);
                return;
              }
            }
            if (typeof video.requestPictureInPicture === 'function') {
              video.requestPictureInPicture()
                .then(() => {
                  if (document.pictureInPictureElement === video) didStartPiP();
                })
                .catch(error => send(`PiP 启动失败：${String(error)}`));
            } else {
              send('当前 WebKit 没有 PiP 媒体接口');
            }
          });

          document.getElementById('stop').addEventListener('click', () => closePiP());
          window.configurePiP = (w, h, delay) => {
            autoCloseDelay = Math.max(0, Math.min(30, delay));
            if (width !== w || height !== h) setVideoSize(w, h);
          };
          window.dispose = () => {
            closePiP();
            if (video.srcObject) video.srcObject.getTracks().forEach(track => track.stop());
          };
        })();
      </script>
    </body>
    </html>
    """#
}
