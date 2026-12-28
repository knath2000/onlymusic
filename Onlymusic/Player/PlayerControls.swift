import AVKit
import SwiftUI

/// The parts the player's screens share.
enum PlayerStyle {
    static let secondary = Color(white: 0.67)
    static let sheet = Color(red: 0.13, green: 0.13, blue: 0.13)
    static let bottom = Color(white: 0.10)
    static let pill = Color.white.opacity(0.11)
}

/// One of the app's own icons (Assets, Player).
struct PlayerIcon: View {
    private let name: String
    private let size: Double

    init(_ name: String, size: Double = 24) {
        self.name = name
        self.size = size
    }

    var body: some View {
        Image("Player/\(name)").resizable().frame(width: size, height: size)
    }
}

/// Answers a touch at once and keeps a full-size target.
struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.55 : 1)
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct IconButton: View {
    let icon: String
    let label: String
    var size = 24.0
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            PlayerIcon(icon, size: size).frame(width: 44, height: 44)
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(label)
    }
}

/// The system's list of speakers and headphones.
struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .white
        picker.activeTintColor = .white
        picker.prioritizesVideoDevices = false
        return picker
    }

    func updateUIView(_ picker: AVRoutePickerView, context: Context) {}
}

/// The position line. Follows the finger, and seeks when it is let go.
struct Scrubber: View {
    let clock: PlayerClock
    let isShown: Bool
    let onSeek: (Double) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var dragged: Double?

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.2, paused: !isShown || !clock.isMoving || dragged != nil || scenePhase == .background)) { context in
            // While paused the timeline's own date is old.
            content(position: dragged ?? clock.position(at: clock.isMoving ? max(context.date, clock.at) : clock.at))
        }
    }

    private func content(position: Double) -> some View {
        let isDragging = dragged != nil
        return VStack(spacing: 4) {
            GeometryReader { area in
                let width = area.size.width
                let x = clock.duration > 0 ? width * min(1, position / clock.duration) : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.45)).frame(height: isDragging ? 5 : 2)
                    Capsule().fill(.white).frame(width: x, height: isDragging ? 5 : 2)
                    Circle().fill(.white).frame(width: 12, height: 12).scaleEffect(isDragging ? 1.5 : 1).offset(x: x - 6)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { touch in
                        guard clock.duration > 0, width > 0 else { return }
                        dragged = clock.duration * min(1, max(0, touch.location.x / width))
                    }
                    .onEnded { _ in
                        if let dragged { onSeek(dragged) }
                        dragged = nil
                    })
            }
            .frame(height: 24)
            .animation(.easeOut(duration: 0.15), value: isDragging)
            HStack {
                Text(Self.text(position))
                Spacer()
                Text(Self.text(clock.duration))
            }
            .font(.system(size: 12).monospacedDigit())
            .foregroundStyle(PlayerStyle.secondary)
        }
        .accessibilityElement()
        .accessibilityLabel("Position")
        .accessibilityValue("\(Self.text(position)) of \(Self.text(clock.duration))")
        .accessibilityAdjustableAction { direction in
            onSeek(max(0, min(clock.duration, position + (direction == .increment ? 10 : -10))))
        }
    }

    static func text(_ seconds: Double) -> String {
        let whole = Int(max(0, seconds))
        let (hours, minutes, rest) = (whole / 3600, whole / 60 % 60, whole % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }
}

/// Shuffle, previous, play, next, repeat.
struct TransportRow: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        let snapshot = model.snapshot
        HStack(spacing: 0) {
            IconButton(icon: "shuffle", label: "Shuffle", size: 26) { model.toggleShuffle() }
                .opacity(snapshot?.shuffle == true ? 1 : 0.6)
                .accessibilityValue(snapshot?.shuffle == true ? "On" : "Off")
            Spacer()
            IconButton(icon: "previous", label: "Previous", size: 34) { model.previous() }
            Spacer()
            Button { model.togglePlaying() } label: {
                PlayerIcon(model.clock.isPlaying ? "pause" : "play", size: 36)
                    .foregroundStyle(.black)
                    .frame(width: 72, height: 72)
                    .background(.white, in: Circle())
            }
            .buttonStyle(PressStyle())
            .accessibilityLabel(model.clock.isPlaying ? "Pause" : "Play")
            Spacer()
            IconButton(icon: "next", label: "Next", size: 34) { model.next() }
            Spacer()
            IconButton(icon: snapshot?.repeat == .one ? "repeat-one" : "repeat", label: "Repeat", size: 26) { model.cycleRepeat() }
                .opacity(snapshot?.repeat == PlayerSnapshot.Repeat.none ? 0.6 : 1)
                .accessibilityValue(snapshot?.repeat == .one ? "This song" : snapshot?.repeat == .all ? "All" : "Off")
        }
        // The icons, not their touch areas, line up with the cover.
        .padding(.horizontal, -9)
    }
}

/// The row of pills under the title.
struct PillRow: View {
    @ObservedObject var model: PlayerModel
    let song: PlayerSnapshot.Song

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                HStack(spacing: 0) {
                    let like = model.rating
                    pillButton(like == .like ? "like-on" : "like", "Like") { model.like() }
                        .accessibilityAddTraits(like == .like ? .isSelected : [])
                    Rectangle().fill(.white.opacity(0.2)).frame(width: 1, height: 22)
                    pillButton(like == .dislike ? "dislike-on" : "dislike", "Dislike") { model.dislike() }
                        .accessibilityAddTraits(like == .dislike ? .isSelected : [])
                }
                .background(PlayerStyle.pill, in: Capsule())
                pill("lyrics", "Lyrics") { model.sheet = .lyrics }
                    .disabled(model.snapshot?.hasLyrics != true)
                    .opacity(model.snapshot?.hasLyrics == true ? 1 : 0.4)
                if model.snapshot?.hasComments == true {
                    pill("comments", model.commentCount.map(Self.short) ?? "", label: "Comments") { model.sheet = .comments }
                }
                pill("save", "Save") { model.runFromMenu("ADD_TO_PLAYLIST", for: song) }
                ShareLink(item: song.link) { pillLabel("share", "Share") }.buttonStyle(PressStyle())
                pill("mix", "Mix") { model.runFromMenu("MIX", for: song) }
            }
            .padding(.horizontal, 18)
        }
        .frame(height: 36)
    }

    private func pillButton(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { PlayerIcon(icon, size: 22).frame(width: 56, height: 36) }
            .buttonStyle(PressStyle())
            .accessibilityLabel(label)
    }

    private func pill(_ icon: String, _ text: String, label: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) { pillLabel(icon, text) }
            .buttonStyle(PressStyle())
            .accessibilityLabel(label ?? text)
    }

    private func pillLabel(_ icon: String, _ text: String) -> some View {
        HStack(spacing: 7) {
            PlayerIcon(icon, size: 22)
            if !text.isEmpty { Text(text).font(.system(size: 14, weight: .semibold)) }
        }
        .padding(.horizontal, 14)
        .frame(height: 36)
        .background(PlayerStyle.pill, in: Capsule())
    }

    /// 3512 as "3.5K".
    static func short(_ count: Int) -> String {
        count.formatted(.number.notation(.compactName).precision(.significantDigits(1...2)).locale(Locale(identifier: "en_US")))
    }
}
