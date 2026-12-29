import SwiftUI
import UIKit

/// Hidden diagnostics sheet (three-finger double tap).
/// Shows installed scripts, content-rule state, adblock stats, navigation and recent bridge logs.
struct DiagnosticsView: View {
    @ObservedObject var store: DiagnosticsStore
    let onReload: () -> Void
    let onTestStream: () -> Void
    let onChoosePlayer: (Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var didCopy = false

    var body: some View {
        NavigationStack {
            List {
                nativeSection
                appSection
                scriptsSection
                if !store.stats.isEmpty { statsSection }
                streamSection
                navigationSection
                logsSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Diagnostics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        copySnapshot()
                    } label: {
                        Label(didCopy ? "Copied" : "Copy diagnostics", systemImage: didCopy ? "checkmark" : "doc.on.doc")
                    }
                    Button {
                        onReload()
                        dismiss()
                    } label: {
                        Label("Reload", systemImage: "arrow.clockwise")
                    }
                }
            }
        }
    }

    private var appSection: some View {
        Section("App") {
            row("Version", AppInfo.versionString)
            row("Content rules", store.contentRulesDescription)
            row("Page loads", "\(store.pageFinishedCount)")
            row("Session started", store.startedAt.formatted(date: .omitted, time: .standard))
        }
    }

    private var scriptsSection: some View {
        Section {
            ForEach(DiagnosticsStore.expectedScripts, id: \.self) { name in
                HStack {
                    Text(name).font(.callout.monospaced())
                    Spacer()
                    if let state = store.scripts[name] {
                        Text("v\(state.version)" + (state.installCount > 1 ? " ×\(state.installCount)" : ""))
                            .font(.callout.monospaced())
                            .foregroundStyle(Color.green)
                    } else {
                        Text("not installed")
                            .font(.callout)
                            .foregroundStyle(Color.red)
                    }
                }
            }
        } header: {
            Text("Scripts")
        } footer: {
            Text("Injected at document start/end. ×N means the script announced itself N times (main frame + iframes).")
        }
    }

    private var statsSection: some View {
        Section("Script stats") {
            ForEach(store.stats.keys.sorted(), id: \.self) { name in
                if let entry = store.stats[name] {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name).font(.callout.monospaced())
                        Text("pruned \(entry.pruned) · blocked \(entry.blocked) · dismissed \(entry.dismissed)" + (entry.ssai ? " · server-side ad seen" : ""))
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                    }
                }
            }
        }
    }

    private var nativeSection: some View {
        Section {
            Picker("Player", selection: Binding(get: { store.playsNatively }, set: { onChoosePlayer($0) })) {
                Text("Native").tag(true)
                Text("Web").tag(false)
            }
            .pickerStyle(.segmented)
            row("Playing now", store.playbackOwner.rawValue)
            if store.playsNatively, let until = store.nativePausedUntil, until > Date() {
                row("Native tries again at", until.formatted(date: .omitted, time: .shortened))
            }
            if let note = store.nativeNote {
                Text(note).font(.caption).foregroundStyle(Color.secondary)
            }
        } header: {
            Text("Player")
        } footer: {
            Text("Native plays songs with Apple's player, and the web player takes over when a song can't be played that way. Web always uses YouTube Music's own player. YouTube's history misses most songs played natively.")
        }
    }

    private var streamSection: some View {
        Section {
            Button(store.isProbingStream ? "Testing…" : "Test current track", action: onTestStream)
                .disabled(store.isProbingStream)
            if let note = store.streamProbeNote {
                Text(note).font(.caption).foregroundStyle(Color.secondary)
            }
            ForEach(store.streamProbes.reversed()) { result in
                VStack(alignment: .leading, spacing: 2) {
                    Label(result.app.isUsable ? "App stream found" : "No app stream",
                          systemImage: result.app.isUsable ? "checkmark.circle" : "xmark.circle")
                        .font(.callout)
                        .foregroundStyle(result.app.isUsable ? Color.green : Color.red)
                    ForEach(result.lines, id: \.self) { line in
                        Text(line).font(.caption.monospaced())
                    }
                }
            }
        } header: {
            Text("Native stream test")
        } footer: {
            Text("Asks YouTube once, without your account, whether this track has a stream Apple's player could use. Nothing is played. Copy diagnostics before closing the app: results aren't saved.")
        }
    }

    private var navigationSection: some View {
        Section("Navigation") {
            VStack(alignment: .leading, spacing: 2) {
                Text("Current URL").font(.caption).foregroundStyle(Color.secondary)
                Text(store.currentURL ?? "—").font(.caption.monospaced()).textSelection(.enabled)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Last navigation event").font(.caption).foregroundStyle(Color.secondary)
                Text(store.lastNavigationURL ?? "—").font(.caption.monospaced()).textSelection(.enabled)
            }
        }
    }

    private var logsSection: some View {
        Section("Recent logs (\(store.logs.count))") {
            if store.logs.isEmpty {
                Text("No bridge logs yet.").foregroundStyle(Color.secondary)
            } else {
                ForEach(store.logs.suffix(60).reversed()) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(entry.date.formatted(date: .omitted, time: .standard))  [\(entry.script)] \(entry.level.rawValue)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(entry.level == .error ? Color.red : Color.secondary)
                        Text(entry.message)
                            .font(.caption.monospaced())
                    }
                }
            }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value)
                .foregroundStyle(Color.secondary)
                .multilineTextAlignment(.trailing)
        }
    }

    private func copySnapshot() {
        UIPasteboard.general.string = store.snapshot()
        didCopy = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            didCopy = false
        }
    }
}

#Preview {
    DiagnosticsView(store: DiagnosticsStore(), onReload: {}, onTestStream: {}, onChoosePlayer: { _ in })
        .preferredColorScheme(.dark)
}
