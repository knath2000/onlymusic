import Combine
import Foundation

/// Owns the long-lived objects for the single browser scene: the web view controller and its
/// diagnostics store. Created once by `ContentView`.
@MainActor
final class BrowserModel: ObservableObject {
    let diagnostics: DiagnosticsStore
    let browser: BrowserController

    /// Presented by the hidden three-finger double tap (docs/SETUP.md).
    @Published var isDiagnosticsPresented = false

    init() {
        let diagnostics = DiagnosticsStore()
        self.diagnostics = diagnostics
        browser = BrowserController(diagnostics: diagnostics)
        browser.onHiddenDiagnosticsGesture = { [weak self] in
            self?.isDiagnosticsPresented = true
        }
    }

    func reload() {
        browser.reload()
    }

    func testStream() {
        Task { await browser.runStreamProbe() }
    }

    func choosePlayer(native: Bool) {
        browser.choosePlayer(native: native)
    }
}
