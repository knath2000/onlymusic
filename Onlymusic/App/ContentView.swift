import SwiftUI

/// Root view. Everything the user sees is YouTube Music's own mobile web UI inside the web
/// view; Onlymusic adds only the hidden diagnostics sheet opened with a three-finger double tap
/// (docs/SETUP.md).
struct ContentView: View {
    @StateObject private var model = BrowserModel()

    var body: some View {
        WebViewContainer(browser: model.browser)
            // Respect the top and bottom safe areas so YouTube Music's own header sits below
            // the status bar / Dynamic Island and its player bar clears the home indicator,
            // like it does in mobile Safari. Horizontal edges stay edge-to-edge.
            .ignoresSafeArea(.container, edges: [.horizontal])
            // Black behind the status bar, matching the forced-dark page (no flash/bright band).
            .background(Color.black.ignoresSafeArea())
            .preferredColorScheme(.dark)
            .sheet(isPresented: $model.isDiagnosticsPresented) {
                DiagnosticsView(
                    store: model.diagnostics,
                    onReload: { model.reload() },
                    onTestStream: { model.testStream() },
                    onToggleNative: { model.toggleNative() }
                )
                .preferredColorScheme(.dark)
            }
    }
}
