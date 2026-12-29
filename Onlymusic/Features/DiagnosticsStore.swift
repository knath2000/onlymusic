import Combine
import Foundation

/// In-memory diagnostics for the hidden diagnostics sheet.
/// Fed by `BrowserController` from typed bridge messages and native web-view callbacks.
@MainActor
final class DiagnosticsStore: ObservableObject {
    struct ScriptState: Equatable {
        var version: String
        var installedAt: Date
        var installCount: Int
    }

    struct LogEntry: Identifiable, Equatable {
        let id = UUID()
        let date: Date
        let script: String
        let level: LogLevel
        let message: String
    }

    enum ContentRuleState: Equatable {
        case pending
        case active(ruleCount: Int)
        case failed
    }

    static let expectedScripts = ScriptLoader.modules.map(\.name)
    private static let maxLogs = 120

    @Published private(set) var scripts: [String: ScriptState] = [:]
    @Published private(set) var logs: [LogEntry] = []
    @Published private(set) var stats: [String: ScriptStats] = [:]
    @Published private(set) var lastNavigationURL: String?
    @Published private(set) var currentURL: String?
    @Published private(set) var pageFinishedCount = 0
    @Published private(set) var contentRules: ContentRuleState = .pending
    @Published private(set) var lastBridgeMessageAt: Date?

    enum PlaybackOwner: String { case web, loading = "web (loading native)", native }

    /// Which player has the sound, and why native last didn't (set by `NativePlayback`).
    @Published var playbackOwner = PlaybackOwner.web
    @Published var nativeNote: String?
    /// The user's choice, and until when native waits after too many refusals.
    @Published var playsNatively = false
    @Published var nativePausedUntil: Date?
    /// Whether the page's player bar shows and controls native. `nil` while the page has the sound.
    @Published var nativeBarConnected: Bool?

    /// Native stream test results, oldest first. Lost when the app closes.
    @Published private(set) var streamProbes: [StreamProbe.Result] = []
    @Published private(set) var isProbingStream = false
    @Published private(set) var streamProbeNote: String?

    let startedAt = Date()

    // MARK: Bridge messages

    func record(_ message: BridgeMessage) {
        lastBridgeMessageAt = Date()
        switch message {
        case let .scriptInstalled(script, version):
            let previous = scripts[script]
            scripts[script] = ScriptState(
                version: version,
                installedAt: Date(),
                installCount: (previous?.installCount ?? 0) + 1
            )
            if previous == nil {
                appendLog(script: script, level: .info, message: "script installed v\(version)")
            }
            Log.log(script: script, level: .info, message: "scriptInstalled v\(version)")

        case let .log(script, level, text):
            log(text, script: script, level: level)

        case let .navigation(url):
            lastNavigationURL = url
            currentURL = url
            Log.log(script: "web", level: .debug, message: "navigation \(url)")

        case let .player(event):
            Log.log(script: "music", level: .debug, message: "player \(event.event) video=\(event.videoId ?? "-")")

        case let .stats(newStats):
            stats[newStats.script] = newStats
            Log.log(
                script: newStats.script,
                level: .debug,
                message: "stats pruned=\(newStats.pruned) blocked=\(newStats.blocked) dismissed=\(newStats.dismissed) ssai=\(newStats.ssai)"
            )

        case .nativeCommand:
            break

        case let .playerSnapshot(snapshot):
            Log.log(script: "player", level: .debug, message: snapshot.map {
                "snapshot items=\($0.items.count) upcoming=\($0.upcoming.count) open=\($0.playerOpen ? 1 : 0)"
            } ?? "snapshot: the page couldn't be read")

        case .pagePlaying:
            Log.log(script: "music", level: .debug, message: "page played during native playback")

        case let .unknown(type):
            appendLog(script: "bridge", level: .debug, message: "unknown message type: \(type)")
        }
    }

    // MARK: Native events

    func setContentRules(_ state: ContentRuleState) {
        contentRules = state
        if case .failed = state {
            Log.log(script: "web", level: .error, message: "content rules failed to load")
        } else {
            Log.log(script: "web", level: .info, message: "content rules: \(contentRulesDescription)")
        }
    }

    func notePageFinished(url: String?) {
        pageFinishedCount += 1
        if let url { currentURL = url }
        Log.log(script: "web", level: .debug, message: "page finished: \(url ?? "-")")
    }

    /// Writes one line to the diagnostics sheet and to os_log.
    func log(_ message: String, script: String, level: LogLevel = .info) {
        appendLog(script: script, level: level, message: message)
        Log.log(script: script, level: level, message: message)
    }

    /// The sheet only.
    private func appendLog(script: String, level: LogLevel, message: String) {
        logs.append(LogEntry(date: Date(), script: script, level: level, message: message))
        if logs.count > Self.maxLogs {
            logs.removeFirst(logs.count - Self.maxLogs)
        }
    }

    // MARK: Native stream test

    /// False while a test is already running.
    func beginStreamProbe() -> Bool {
        guard !isProbingStream else { return false }
        isProbingStream = true
        streamProbeNote = nil
        return true
    }

    /// `nil` means no track was loaded.
    func endStreamProbe(_ result: StreamProbe.Result?) {
        isProbingStream = false
        guard let result else {
            streamProbeNote = "No track is loaded. Play one first."
            return
        }
        addStreamProbe(result)
    }

    func addStreamProbe(_ result: StreamProbe.Result) {
        streamProbes.append(result)
        Log.log(script: "music", level: .info, message: "stream probe page: \(result.page.summary) app: \(result.app.summary)")
    }

    // MARK: Snapshots

    var contentRulesDescription: String {
        switch contentRules {
        case .pending: return "pending"
        case let .active(ruleCount): return "active (\(ruleCount) rules)"
        case .failed: return "not loaded"
        }
    }

    /// Plain-text dump behind the "Copy diagnostics" button.
    func snapshot() -> String {
        var lines: [String] = []
        lines.append("Onlymusic diagnostics")
        lines.append("App: \(AppInfo.versionString)")
        lines.append("Session started: \(Self.timestampFormatter.string(from: startedAt))")
        lines.append("Content rules: \(contentRulesDescription)")
        lines.append("Page loads finished: \(pageFinishedCount)")
        lines.append("Current URL: \(currentURL ?? "-")")
        lines.append("Playback owner: \(playbackOwner.rawValue)" + (nativeNote.map { " (last: \($0))" } ?? ""))
        lines.append("Player: \(playsNatively ? "Native" : "Web")" + (nativePausedUntil.map { " (web only until \($0.formatted(date: .omitted, time: .shortened)))" } ?? ""))
        if let nativeBarConnected { lines.append("Player bar: \(nativeBarConnected ? "connected" : "not connected") to native") }
        lines.append("Last navigation event: \(lastNavigationURL ?? "-")")
        lines.append("")
        lines.append("Scripts:")
        for name in Self.expectedScripts {
            if let state = scripts[name] {
                lines.append("  \(name) v\(state.version) (installs: \(state.installCount))")
            } else {
                lines.append("  \(name) NOT INSTALLED")
            }
        }
        for (name, state) in scripts.sorted(by: { $0.key < $1.key }) where !Self.expectedScripts.contains(name) {
            lines.append("  \(name) v\(state.version) (extra, installs: \(state.installCount))")
        }
        if !stats.isEmpty {
            lines.append("")
            lines.append("Stats:")
            for name in stats.keys.sorted() {
                guard let entry = stats[name] else { continue }
                lines.append("  \(name): pruned=\(entry.pruned) blocked=\(entry.blocked) dismissed=\(entry.dismissed) ssai=\(entry.ssai)")
            }
        }
        if !streamProbes.isEmpty {
            lines.append("")
            lines.append("Native stream tests:")
            for result in streamProbes {
                lines.append("  \(Self.timestampFormatter.string(from: result.date)) " + result.lines.joined(separator: "\n    "))
            }
        }
        lines.append("")
        lines.append("Recent logs:")
        for entry in logs.suffix(60) {
            lines.append("  \(Self.timestampFormatter.string(from: entry.date)) [\(entry.script)] \(entry.level.rawValue): \(entry.message)")
        }
        return lines.joined(separator: "\n")
    }

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}
