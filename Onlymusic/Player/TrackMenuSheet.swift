import SwiftUI

/// A song's ⋮ menu: three tiles, then the page's other rows in the app's order.
struct TrackMenuSheet: View {
    @ObservedObject var model: PlayerModel
    let song: PlayerSnapshot.Song
    @Environment(\.dismiss) private var dismiss
    @State private var items: [TrackMenuItem] = []

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(.white.opacity(0.18)).frame(height: 1)
            ScrollView {
                VStack(spacing: 0) {
                    tiles.padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 14)
                    ForEach(rows) { item in
                        Button { run(item) } label: {
                            HStack(spacing: 24) {
                                PlayerIcon(item.symbol)
                                Text(item.title).font(.system(size: 16))
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 48)
                        }
                        .buttonStyle(PressStyle())
                    }
                }
                .padding(.bottom, 24)
            }
        }
        .task { items = await model.menu(for: song) }
    }

    private var header: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(song.title).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                Text([song.artist, song.length].filter { !$0.isEmpty }.joined(separator: " • "))
                    .font(.system(size: 12)).foregroundStyle(PlayerStyle.secondary).lineLimit(1)
            }
            Spacer()
            IconButton(icon: model.rating == .like ? "like-on" : "like", label: "Like") { model.like() }
            IconButton(icon: "close", label: "Close") { dismiss() }
        }
        .padding(.leading, 16).padding(.trailing, 6)
        .frame(height: 64)
    }

    private var tiles: some View {
        HStack(alignment: .top, spacing: 16) {
            tile("QUEUE_PLAY_NEXT", "play-next", "Play next")
            tile("ADD_TO_PLAYLIST", "save", "Save to playlist")
            ShareLink(item: song.link) { tileLabel("share", "Share") }.buttonStyle(PressStyle())
        }
    }

    private func tile(_ kind: String, _ icon: String, _ title: String) -> some View {
        let item = items.first { $0.icon == kind }
        return Button { if let item { run(item) } } label: { tileLabel(icon, title) }
            .buttonStyle(PressStyle())
            .disabled(item == nil)
            .opacity(item == nil ? 0.4 : 1)
    }

    private func tileLabel(_ icon: String, _ title: String) -> some View {
        VStack(spacing: 10) {
            PlayerIcon(icon)
                .frame(maxWidth: .infinity, minHeight: 64)
                .background(PlayerStyle.pill, in: RoundedRectangle(cornerRadius: 8))
            Text(title).font(.system(size: 13, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
        }
    }

    /// The tiles and the header's like button have theirs already.
    private var rows: [TrackMenuItem] {
        let shownAbove: Set = ["QUEUE_PLAY_NEXT", "ADD_TO_PLAYLIST", "SHARE", "FAVORITE", "UNFAVORITE"]
        return items.filter { !shownAbove.contains($0.icon) }
    }

    private func run(_ item: TrackMenuItem) {
        dismiss()
        model.run(item, for: song)
    }
}

extension TrackMenuItem {
    /// The app's own icon for YouTube's name.
    var symbol: String {
        switch icon {
        case "MIX": "mix"
        case "QUEUE_PLAY_NEXT": "play-next"
        case "ADD_TO_REMOTE_QUEUE": "add-to-queue"
        case "BOOKMARK_BORDER", "BOOKMARK": on ? "bookmark-on" : "bookmark"
        case "ALBUM": "album"
        case "ARTIST": "artist"
        case "PEOPLE_GROUP": "credits"
        case "KEEP", "KEEP_OFF": "pin"
        case "DISMISS_QUEUE": "dismiss-queue"
        case "REMOVE", "REMOVE_FROM_PLAYLIST": "remove"
        case "FLAG": "report"
        case "ADD_TO_PLAYLIST": "save"
        case "SHARE": "share"
        default: "song"
        }
    }
}

extension PlayerSnapshot.Song {
    var link: URL { URL(string: "https://music.youtube.com/watch?v=\(videoId)") ?? BrowserController.startURL }
}
