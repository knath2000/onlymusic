import Foundation

/// The stream test in the diagnostics sheet (docs/NATIVE_AUDIO.md, N0): what the page was offered
/// and what the app can get for the same track. Results never hold stream addresses, IP addresses
/// or visitor IDs.
nonisolated enum StreamProbe {
    /// What the page's own player was offered (`music.js` streamProbe).
    struct Page: Decodable, Equatable {
        let videoId: String
        /// False if the page's response still describes another track.
        let matches: Bool
        let trackType: String
        let audioFormats: Int
        let direct: [Int]
        let ciphered: [Int]
        let hls: Bool
        let sabr: Bool
        let ads: Bool

        var summary: String {
            guard matches else { return "no response for this track yet" }
            func list(_ itags: [Int]) -> String { itags.isEmpty ? "-" : itags.map(String.init).joined(separator: ",") }
            return "hls=\(hls ? 1 : 0) direct=\(list(direct)) ciphered=\(list(ciphered)) " +
                "sabr=\(sabr ? 1 : 0) audio=\(audioFormats) ads=\(ads ? 1 : 0)"
        }
    }

    struct Result: Identifiable {
        let id = UUID()
        let date = Date()
        let title: String
        let vpn: Bool
        let page: Page
        let app: MusicStreamResolver.Answer

        var lines: [String] {
            ["\(title) [\(page.videoId)] type=\(page.trackType.isEmpty ? "-" : page.trackType) vpn=\(vpn ? 1 : 0)",
             "page: \(page.summary)",
             "app: \(app.summary)"]
        }
    }
}
