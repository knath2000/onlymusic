import Foundation

/// Checks whether a track has an audio stream AVPlayer could open (docs/NATIVE_AUDIO.md, N0).
/// Diagnostics only: it runs on a tap, plays nothing and never retries. Results never hold
/// stream addresses, IP addresses or visitor IDs. No UIKit or WebKit, so
/// `scripts/tests/stream-probe` runs it on the Mac.
enum StreamProbe {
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

    enum Outcome: String {
        case ok, bot, http403, http429, other, error
    }

    /// What one cookie-free request got.
    struct App: Equatable {
        var outcome: Outcome
        var http: Int?
        var status = "-"
        var ads = false
        /// YouTube gave a playlist address.
        var hls = false
        /// Answer to fetching that playlist, and what it lists.
        var playlistHTTP: Int?
        var playlist: Playlist?
        var ip = "unknown"
        var cellular = false
        var milliseconds = 0

        /// The playlist could really be fetched and lists something.
        var isUsable: Bool { outcome == .ok && playlistHTTP == 200 && playlist?.isEmpty == false }

        var summary: String {
            var parts = ["result=\(outcome.rawValue)", "http=\(http.map(String.init) ?? "-")", "status=\(status)",
                         "hls=\(hls ? 1 : 0)", "ads=\(ads ? 1 : 0)"]
            if hls { parts.append("playlist=\(playlistHTTP.map(String.init) ?? "failed")") }
            if let playlist { parts.append(playlist.summary) }
            parts += ["cellular=\(cellular ? 1 : 0)", "ip=\(ip)", "ms=\(milliseconds)"]
            return parts.joined(separator: " ")
        }
    }

    struct Playlist: Equatable {
        /// Audio that can be played without the picture.
        var audioTracks = 0
        var variants = 0
        var codecs: [String] = []

        var isEmpty: Bool { audioTracks == 0 && variants == 0 }
        var summary: String {
            "audioTracks=\(audioTracks) variants=\(variants) codecs=\(codecs.isEmpty ? "-" : codecs.joined(separator: "+"))"
        }
    }

    struct Result: Identifiable {
        let id = UUID()
        let date = Date()
        let title: String
        let vpn: Bool
        let page: Page
        let app: App

        var lines: [String] {
            ["\(title) [\(page.videoId)] type=\(page.trackType.isEmpty ? "-" : page.trackType) vpn=\(vpn ? 1 : 0)",
             "page: \(page.summary)",
             "app: \(app.summary)"]
        }
    }

    // MARK: Request

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config)
    }()

    private static let clientVersion = "0.147.945"
    private static let userAgent =
        "com.google.ios.youtubeproducer/\(clientVersion) (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)"

    /// The request Onlyu's native player uses: one `IOS_PRODUCER` call without cookies or
    /// account data, then one fetch of the playlist it names.
    static func run(videoId: String) async -> App {
        await fetch(videoId: videoId).app
    }

    /// As `run`, with the address of the audio-only playlist for the player. The address must
    /// not be logged or stored.
    static func fetch(videoId: String) async -> (app: App, audio: URL?) {
        let started = Date()
        let metrics = Metrics()
        var result: App
        var playlistURL: URL?
        do {
            let (data, response) = try await session.data(for: playerRequest(videoId: videoId), delegate: metrics)
            (result, playlistURL) = parse(data, http: (response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch {
            result = App(outcome: .error, status: errorName(error))
        }
        result.milliseconds = Int(Date().timeIntervalSince(started) * 1000)
        if let connection = metrics.connection {
            result.ip = family(connection.localAddress)
            result.cellular = connection.isCellular
        }
        guard let playlistURL else { return (result, nil) }
        var audio: URL?
        var request = URLRequest(url: playlistURL)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let (data, response) = try? await session.data(for: request) {
            result.playlistHTTP = (response as? HTTPURLResponse)?.statusCode
            if result.playlistHTTP == 200 {
                let text = String(decoding: data, as: UTF8.self)
                result.playlist = playlist(text)
                audio = audioURL(in: text, base: playlistURL)
            }
        }
        return (result, audio)
    }

    private static func playerRequest(videoId: String) throws -> URLRequest {
        var request = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "context": ["client": [
                "clientName": "IOS_PRODUCER",
                "clientVersion": clientVersion,
                "deviceMake": "Apple",
                "deviceModel": "iPhone16,2",
                "osName": "iPhone",
                "osVersion": "18.3.2.22D82",
                "userAgent": userAgent,
                "hl": "en",
                "gl": "US"
            ]],
            "videoId": videoId,
            "contentCheckOk": true,
            "racyCheckOk": true
        ] as [String: Any])
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("92", forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(clientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")
        return request
    }

    // MARK: Parsing

    static func parse(_ data: Data, http: Int) -> (App, URL?) {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let playability = json["playabilityStatus"] as? [String: Any]
        let status = playability?["status"] as? String ?? "-"
        let address = (json["streamingData"] as? [String: Any])?["hlsManifestUrl"] as? String
        let url = address.flatMap { URL(string: $0) }
        let outcome = classify(http: http, status: status, reason: playability?["reason"] as? String ?? "")
        let ads = ["adPlacements", "playerAds", "adSlots"].contains { (json[$0] as? [Any])?.isEmpty == false }
        let app = App(outcome: outcome, http: http, status: status, ads: ads, hls: url != nil)
        return (app, outcome == .ok ? url : nil)
    }

    static func classify(http: Int, status: String, reason: String) -> Outcome {
        if http == 403 { return .http403 }
        if http == 429 { return .http429 }
        if status == "LOGIN_REQUIRED",
           reason.range(of: "\\bbot\\b", options: [.regularExpression, .caseInsensitive]) != nil { return .bot }
        return http == 200 && status == "OK" ? .ok : .other
    }

    /// Reads a master playlist. Audio counts as separate if it has its own track or a variant
    /// without a picture.
    static func playlist(_ text: String) -> Playlist {
        var result = Playlist()
        var codecs = Set<String>()
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("#EXT-X-MEDIA:"), line.contains("TYPE=AUDIO"), line.contains("URI=") {
                result.audioTracks += 1
            } else if line.hasPrefix("#EXT-X-STREAM-INF:") {
                result.variants += 1
                if !line.contains("RESOLUTION=") { result.audioTracks += 1 }
                if let start = line.range(of: "CODECS=\"") {
                    for codec in line[start.upperBound...].prefix(while: { $0 != "\"" }).split(separator: ",") {
                        codecs.insert(String(codec.prefix(while: { $0 != "." })).trimmingCharacters(in: .whitespaces))
                    }
                }
            }
        }
        result.codecs = codecs.sorted()
        return result
    }

    /// The audio track to play without the picture: AAC-LC (about 128 kbps) before the
    /// low-bitrate one, and the default language first.
    static func audioURL(in text: String, base: URL) -> URL? {
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        func value(_ name: String, in line: String) -> String? {
            guard let start = line.range(of: "[:,]\(name)=\"", options: .regularExpression) else { return nil }
            return String(line[start.upperBound...].prefix(while: { $0 != "\"" }))
        }
        let better = Set(lines.filter { $0.hasPrefix("#EXT-X-STREAM-INF:") && $0.contains("mp4a.40.2") }
            .compactMap { value("AUDIO", in: $0) })
        let tracks = lines.filter { $0.hasPrefix("#EXT-X-MEDIA:") && $0.contains("TYPE=AUDIO") && value("URI", in: $0) != nil }
        func score(_ line: String) -> Int {
            (better.contains(value("GROUP-ID", in: line) ?? "") ? 2 : 0) + (line.contains("DEFAULT=YES") ? 1 : 0)
        }
        guard let best = tracks.max(by: { score($0) < score($1) }), let address = value("URI", in: best) else { return nil }
        return URL(string: address, relativeTo: base)?.absoluteURL
    }

    /// v4 or v6; the address itself is not kept.
    static func family(_ address: String?) -> String {
        guard let address, !address.isEmpty else { return "unknown" }
        return address.contains(":") && !address.lowercased().hasPrefix("::ffff:") ? "v6" : "v4"
    }

    /// Domain and code only: the description can contain the address.
    private static func errorName(_ error: Error) -> String {
        let error = error as NSError
        return "\(error.domain)#\(error.code)"
    }

    /// The connection a request went over, which URLSession only tells its delegate.
    private final class Metrics: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var collected: URLSessionTaskTransactionMetrics?

        var connection: URLSessionTaskTransactionMetrics? {
            lock.lock()
            defer { lock.unlock() }
            return collected
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            lock.lock()
            defer { lock.unlock() }
            collected = metrics.transactionMetrics.last
        }
    }
}
