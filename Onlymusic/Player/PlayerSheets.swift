import SwiftUI

/// What can be opened over the full player.
enum PlayerSheet: Identifiable {
    case menu(PlayerSnapshot.Song)
    case queue, lyrics, comments

    var id: String {
        switch self {
        case .menu: "menu"
        case .queue: "queue"
        case .lyrics: "lyrics"
        case .comments: "comments"
        }
    }
}

struct PlayerSheetView: View {
    @ObservedObject var model: PlayerModel
    let sheet: PlayerSheet

    var body: some View {
        Group {
            switch sheet {
            case let .menu(song):
                TrackMenuSheet(model: model, song: song).presentationDetents([.fraction(0.83), .large])
            case .queue:
                QueueSheet(model: model).presentationDetents([.medium, .large])
            case .lyrics:
                LyricsSheet(model: model).presentationDetents([.medium, .large])
            case .comments:
                CommentsSheet(model: model).presentationDetents([.medium, .large])
            }
        }
        .foregroundStyle(.white)
        .presentationBackground(PlayerStyle.sheet)
        .presentationDragIndicator(.hidden)
    }
}

/// A sheet's title and close button.
struct SheetHeader: View {
    @Environment(\.dismiss) private var dismiss
    let title: String

    var body: some View {
        HStack {
            Text(title).font(.system(size: 18, weight: .bold)).accessibilityAddTraits(.isHeader)
            Spacer()
            IconButton(icon: "close", label: "Close") { dismiss() }
        }
        .padding(.leading, 20).padding(.trailing, 8).padding(.top, 10)
    }
}

/// Loading, then the content, or why there is none.
struct LoadedContent<Value, Content: View>: View {
    let load: () async -> Value?
    let failure: String
    @ViewBuilder let content: (Value) -> Content
    @State private var value: Value?
    @State private var isDone = false

    var body: some View {
        Group {
            if let value {
                content(value)
            } else if isDone {
                Text(failure).foregroundStyle(PlayerStyle.secondary).padding(32)
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            value = await load()
            isDone = true
        }
    }
}

struct LyricsSheet: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Lyrics")
            LoadedContent(load: { await model.lyrics() }, failure: "Lyrics aren't available.") { lyrics in
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        Text(lyrics.text).font(.system(size: 18, weight: .medium)).lineSpacing(7)
                        Text(lyrics.source).font(.system(size: 12)).foregroundStyle(PlayerStyle.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                }
            }
            // Another song starts: its own lyrics.
            .id(model.song?.videoId)
        }
    }
}

struct CommentsSheet: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Comments")
            LoadedContent(load: { await model.comments() }, failure: "Comments aren't available.") { answer in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        ForEach(answer.comments) { comment in row(comment) }
                    }
                    .padding(20)
                }
            }
            .id(model.song?.videoId)
        }
    }

    private func row(_ comment: Comments.Comment) -> some View {
        HStack(alignment: .top, spacing: 12) {
            AsyncImage(url: URL(string: comment.avatar)) { $0.resizable() } placeholder: { Color(white: 0.25) }
                .frame(width: 32, height: 32)
                .clipShape(Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("\(comment.author) · \(comment.time)").font(.system(size: 12)).foregroundStyle(PlayerStyle.secondary)
                Text(comment.text).font(.system(size: 14))
                if !comment.likes.isEmpty {
                    HStack(spacing: 4) {
                        PlayerIcon("like", size: 14)
                        Text(comment.likes).font(.system(size: 12))
                    }
                    .foregroundStyle(PlayerStyle.secondary)
                    .accessibilityElement()
                    .accessibilityLabel("\(comment.likes) likes")
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}
