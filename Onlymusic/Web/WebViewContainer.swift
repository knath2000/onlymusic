import SwiftUI

/// Bridges the root container view owned by `BrowserController` (the single YouTube Music web
/// view) into SwiftUI.
struct WebViewContainer: UIViewRepresentable {
    let browser: BrowserController

    func makeUIView(context: Context) -> UIView {
        browser.rootView
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}
