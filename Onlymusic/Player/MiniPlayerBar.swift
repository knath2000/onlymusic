import SwiftUI

/// The bar above the bottom edge while the full player is closed.
struct MiniPlayerBar: View {
    @ObservedObject var model: PlayerModel
    let song: PlayerSnapshot.Song
    let isShown: Bool
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        HStack(spacing: 4) {
            Button { model.isExpanded = true } label: {
                HStack(spacing: 12) {
                    ArtworkView(address: song.artwork)
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(song.title).font(.system(size: 15, weight: .medium)).lineLimit(1)
                        Text(song.artist).font(.system(size: 13)).foregroundStyle(PlayerStyle.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the player")
            IconButton(icon: model.clock.isPlaying ? "pause" : "play", label: model.clock.isPlaying ? "Pause" : "Play", size: 28) {
                model.togglePlaying()
            }
            IconButton(icon: "next", label: "Next", size: 26) { model.next() }
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .background(PlayerStyle.sheet)
        .overlay(alignment: .bottom) { progress }
    }

    private var progress: some View {
        TimelineView(.animation(minimumInterval: 0.5, paused: !isShown || !model.clock.isMoving || scenePhase == .background)) { context in
            let clock = model.clock
            let position = clock.position(at: clock.isMoving ? max(context.date, clock.at) : clock.at)
            GeometryReader { area in
                Rectangle().fill(.white.opacity(0.2))
                Rectangle().fill(.white)
                    .frame(width: clock.duration > 0 ? area.size.width * min(1, position / clock.duration) : 0)
            }
        }
        .frame(height: 2)
        .accessibilityHidden(true)
    }
}
