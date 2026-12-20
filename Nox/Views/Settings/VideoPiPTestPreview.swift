import SwiftUI
import UIKit

struct VideoPiPTestPreview: UIViewRepresentable {
    let controller: VideoPiPTestController

    func makeUIView(context: Context) -> UIView {
        controller.makePreviewView()
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}
