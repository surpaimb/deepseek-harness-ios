import SwiftUI
import UIKit

struct VerificationBrowserCanvas: UIViewRepresentable {
    let browserView: UIView

    func makeUIView(context: Context) -> UIView { browserView }
    func updateUIView(_ uiView: UIView, context: Context) {}
}
