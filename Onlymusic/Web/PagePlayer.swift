import WebKit

/// The web player, as native code sees it: runs `PageCall`s in the page.
@MainActor
final class PagePlayer {
    private let webView: WKWebView

    init(webView: WKWebView) {
        self.webView = webView
    }

    /// Throws only if the page couldn't be reached. A missing function answers `false`.
    func run(_ call: PageCall) async throws -> Bool {
        (try await webView.evaluateJavaScript(call.source) as? NSNumber)?.boolValue ?? false
    }

    /// As `run`, with `false` if the page couldn't be reached.
    @discardableResult
    func ask(_ call: PageCall) async -> Bool {
        (try? await run(call)) ?? false
    }

    func number(_ call: PageCall) async -> Double? {
        (try? await webView.evaluateJavaScript(call.source) as? NSNumber)?.doubleValue
    }

    func text(_ call: PageCall) async -> String? {
        try? await webView.evaluateJavaScript(call.source) as? String
    }

    /// For calls that answer with JSON text later (a promise).
    func load<Answer: Decodable>(_ type: Answer.Type, from call: PageCall) async -> Answer? {
        let answer = try? await webView.callAsyncJavaScript("return await \(call.source)", contentWorld: .page)
        guard let text = answer as? String else { return nil }
        return try? JSONDecoder().decode(type, from: Data(text.utf8))
    }

    /// For calls that answer with JSON text.
    func decode<Answer: Decodable>(_ type: Answer.Type, from call: PageCall) async -> Answer? {
        guard let text = await text(call) else { return nil }
        return try? JSONDecoder().decode(type, from: Data(text.utf8))
    }
}
