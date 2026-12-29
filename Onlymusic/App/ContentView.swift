import SwiftUI

/// Root view: YouTube Music's own mobile web UI inside the web view, with the native player over the
/// page's own (docs/ARCHITECTURE.md §8), and the hidden
/// diagnostics sheet opened with a three-finger double tap (docs/SETUP.md).
struct ContentView: View {
    @StateObject private var model = BrowserModel()

    var body: some View {
        WebViewContainer(browser: model.browser)
            // Respect the top and bottom safe areas so YouTube Music's own header sits below
            // the status bar / Dynamic Island and its player bar clears the home indicator,
            // like it does in mobile Safari. Horizontal edges stay edge-to-edge.
            .ignoresSafeArea(.container, edges: [.horizontal])
            .overlay { NativePlayerView(model: model.browser.player) }
            // Black behind the status bar, matching the forced-dark page (no flash/bright band).
            .background(Color.black.ignoresSafeArea())
            .preferredColorScheme(.dark)
            .sheet(isPresented: $model.isDiagnosticsPresented) {
                DiagnosticsView(
                    store: model.diagnostics,
                    onReload: { model.reload() },
                    onTestStream: { model.testStream() },
                    onChoosePlayer: { model.choosePlayer(native: $0) }
                )
                .preferredColorScheme(.dark)
            }
    }
}
