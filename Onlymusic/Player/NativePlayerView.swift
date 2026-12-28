import SwiftUI

/// The native player over the web view: the full player, or the mini bar exactly where the page has
/// its own. Shown only while the page can be read; touches elsewhere reach the page.
struct NativePlayerView: View {
    @ObservedObject var model: PlayerModel
    /// How far the full player is pulled away from where it rests, down being positive.
    @State private var pull = 0.0

    var body: some View {
        if let snapshot = model.snapshot, snapshot.playerVisible, let song = model.song {
            GeometryReader { area in
                let insets = area.safeAreaInsets
                let height = area.size.height + insets.top + insets.bottom
                let resting = model.isExpanded ? 0 : height
                let offset = min(height, max(0, resting + pull))
                let shown = 1 - offset / height
                ZStack(alignment: .top) {
                    MiniPlayerBar(model: model, song: song, isShown: shown < 1)
                        .frame(height: max(56, snapshot.bar?.height ?? 64))
                        // Not the stack's height, which is the full player's.
                        .frame(height: area.size.height, alignment: .bottom)
                        .opacity(1 - min(1, shown * 4))
                        .simultaneousGesture(openingDrag(height: height))
                        .accessibilityHidden(model.isExpanded)
                    FullPlayer(model: model, song: song, insets: insets, isShown: shown > 0,
                               onPull: { pull = max(0, $0) }, onLetGo: { settle($0, predicted: $1, height: height) })
                        .frame(width: area.size.width, height: height)
                        .offset(y: offset - insets.top)
                        .allowsHitTesting(model.isExpanded)
                        .accessibilityHidden(!model.isExpanded)
                }
            }
            .foregroundStyle(.white)
            .animation(.spring(response: 0.36, dampingFraction: 0.92), value: model.isExpanded)
            .sheet(item: $model.sheet) { sheet in
                PlayerSheetView(model: model, sheet: sheet).preferredColorScheme(.dark)
            }
        }
    }

    private func openingDrag(height: Double) -> some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .global)
            .onChanged { pull = min(0, $0.translation.height) }
            .onEnded { settle($0.translation.height, predicted: $0.predictedEndTranslation.height, height: height) }
    }

    /// Goes where the finger was heading.
    private func settle(_ distance: Double, predicted: Double, height: Double) {
        withAnimation(.spring(response: 0.36, dampingFraction: 0.92)) {
            if model.isExpanded {
                if predicted > height * 0.3 { model.isExpanded = false }
            } else if predicted < -height * 0.2 {
                model.isExpanded = true
            }
            pull = 0
        }
    }
}

struct FullPlayer: View {
    @ObservedObject var model: PlayerModel
    let song: PlayerSnapshot.Song
    let insets: EdgeInsets
    let isShown: Bool
    let onPull: (Double) -> Void
    let onLetGo: (_ distance: Double, _ predicted: Double) -> Void

    private enum Direction { case down, up, sideways }
    @State private var direction: Direction?
    @State private var slide = 0.0
    @State private var tint = Color(white: 0.22)
    @State private var startedOnCover = false

    var body: some View {
        GeometryReader { area in
            let width = area.size.width
            // Everything but the cover needs about 430 points; small phones get a smaller cover.
            let side = max(140, min(width - 64, area.size.height - insets.top - insets.bottom - 430))
            VStack(spacing: 0) {
                topRow.padding(.horizontal, 6).padding(.top, insets.top + 10)
                Spacer(minLength: 8).frame(maxHeight: 24)
                cover(side: side, width: width)
                Spacer(minLength: 12)
                VStack(alignment: .leading, spacing: 5) {
                    Text(song.title).font(.system(size: 24, weight: .bold)).lineLimit(1)
                    Text(song.artist).font(.system(size: 16)).foregroundStyle(PlayerStyle.secondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 32)
                .accessibilityElement(children: .combine)
                Spacer(minLength: 12)
                PillRow(model: model, song: song)
                Spacer(minLength: 8)
                Scrubber(clock: model.clock, isShown: isShown) { model.seek(to: $0) }.padding(.horizontal, 32)
                Spacer(minLength: 4).frame(maxHeight: 8)
                TransportRow(model: model).padding(.horizontal, 32)
                Spacer(minLength: 8)
                queueHandle.padding(.bottom, insets.bottom + 8)
            }
            .frame(width: width, height: area.size.height)
            .background(LinearGradient(colors: [tint, PlayerStyle.bottom], startPoint: .top, endPoint: .bottom))
            .contentShape(Rectangle())
            .gesture(drag(width: width, coverBottom: insets.top + 80 + side))
        }
        .overlay(alignment: .bottom) { toast }
    }

    private var topRow: some View {
        ZStack {
            // The page's video can't be shown here yet.
            HStack(spacing: 0) {
                Text("Song").frame(width: 66, height: 32).background(PlayerStyle.pill, in: Capsule())
                Text("Video").frame(width: 71, height: 32)
            }
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white.opacity(0.4))
            .background(.black.opacity(0.18), in: Capsule())
            .accessibilityHidden(true)
            HStack(spacing: 4) {
                IconButton(icon: "collapse", label: "Minimise player") { model.isExpanded = false }
                Spacer()
                AirPlayButton().frame(width: 44, height: 44)
                IconButton(icon: "more", label: "More") { model.sheet = .menu(song) }
            }
        }
    }

    private func cover(side: Double, width: Double) -> some View {
        ZStack {
            if let before = model.neighbour(-1) { coverImage(before, side: side).offset(x: slide - width) }
            if let after = model.neighbour(1) { coverImage(after, side: side).offset(x: slide + width) }
            coverImage(song, side: side) { artwork in
                withAnimation(.easeInOut(duration: 0.4)) { tint = artwork.tint }
            }
            .offset(x: slide)
        }
        .frame(width: width, height: side)
    }

    private func coverImage(_ song: PlayerSnapshot.Song, side: Double,
                            onLoad: @escaping (ArtworkStore.Artwork) -> Void = { _ in }) -> some View {
        ArtworkView(address: song.artwork, onLoad: onLoad)
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var queueHandle: some View {
        Button { model.sheet = .queue } label: {
            Text(model.queueName.uppercased())
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(PlayerStyle.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(PressStyle())
        .padding(.horizontal, 32)
        .accessibilityLabel("Up next, \(model.queueName)")
    }

    @ViewBuilder private var toast: some View {
        if let message = model.toast {
            Text(message)
                .font(.system(size: 14, weight: .medium))
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(Color(white: 0.24), in: RoundedRectangle(cornerRadius: 8))
                .padding(.bottom, insets.bottom + 8)
                .transition(.opacity)
        }
    }

    /// Down shrinks the player, up opens the queue, sideways on the cover changes the song.
    private func drag(width: Double, coverBottom: Double) -> some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .onChanged { touch in
                let move = touch.translation
                if direction == nil {
                    let onCover = touch.startLocation.y > insets.top + 50 && touch.startLocation.y < coverBottom
                    if abs(move.width) > abs(move.height) {
                        guard onCover else { return }
                        direction = .sideways
                    } else {
                        direction = move.height > 0 ? .down : .up
                    }
                }
                switch direction {
                case .down: onPull(move.height)
                case .sideways:
                    let blocked = model.neighbour(move.width < 0 ? 1 : -1) == nil
                    slide = move.width * (blocked ? 0.25 : 1)
                case .up, nil: break
                }
            }
            .onEnded { touch in
                defer { direction = nil }
                switch direction {
                case .down: onLetGo(touch.translation.height, touch.predictedEndTranslation.height)
                case .up: if touch.translation.height < -40 { model.sheet = .queue }
                case .sideways: changeSong(touch.predictedEndTranslation.width, width: width)
                case nil: break
                }
            }
    }

    private func changeSong(_ predicted: Double, width: Double) {
        let step = predicted < 0 ? 1 : -1
        guard abs(predicted) > width * 0.4, let target = model.neighbour(step) else {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { slide = 0 }
            return
        }
        withAnimation(.easeOut(duration: 0.22)) {
            slide = -Double(step) * width
        } completion: {
            // The new cover is now where the old one was.
            model.play(target)
            slide = 0
        }
    }
}
