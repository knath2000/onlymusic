import SwiftUI

/// The queue, and what autoplay adds after it.
struct QueueSheet: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        let snapshot = model.snapshot
        VStack(spacing: 0) {
            header
            ScrollViewReader { list in
                List {
                    ForEach(snapshot?.items ?? []) { song in
                        row(song, isCurrent: song.key == snapshot?.currentKey, canMove: true)
                            .swipeActions(edge: .trailing) {
                                if song.key != snapshot?.currentKey {
                                    Button("Remove", role: .destructive) { model.runFromMenu("REMOVE", for: song) }
                                }
                            }
                    }
                    .onMove(perform: move)
                    if let snapshot {
                        autoplay(snapshot)
                        if snapshot.autoplay {
                            ForEach(snapshot.upcoming) { row($0, isCurrent: $0.key == snapshot.currentKey, canMove: false) }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, 56)
                .onAppear { if let key = snapshot?.currentKey { list.scrollTo(key, anchor: .top) } }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Playing from").font(.system(size: 12)).foregroundStyle(PlayerStyle.secondary)
                Text(model.queueName).font(.system(size: 16, weight: .semibold)).lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            Spacer()
            Button { model.saveQueue() } label: {
                HStack(spacing: 6) {
                    PlayerIcon("save", size: 20)
                    Text("Save").font(.system(size: 14, weight: .semibold))
                }
                .foregroundStyle(.black)
                .padding(.horizontal, 14)
                .frame(height: 36)
                .background(.white, in: Capsule())
            }
            .buttonStyle(PressStyle())
        }
        .padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 10)
    }

    private func row(_ song: PlayerSnapshot.Song, isCurrent: Bool, canMove: Bool) -> some View {
        Button { if isCurrent { model.togglePlaying() } else { model.play(song) } } label: {
            HStack(spacing: 12) {
                ArtworkThumbnail(address: song.artwork)
                    .overlay {
                        if isCurrent {
                            Color.black.opacity(0.5)
                            PlayerIcon(model.clock.isPlaying ? "pause" : "play", size: 22)
                        }
                    }
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title).font(.system(size: 15, weight: .medium)).lineLimit(1)
                    Text([song.artist, song.length].filter { !$0.isEmpty }.joined(separator: " • "))
                        .font(.system(size: 13)).foregroundStyle(PlayerStyle.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                if canMove { PlayerIcon("handle", size: 22).foregroundStyle(PlayerStyle.secondary).accessibilityHidden(true) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .listRowInsets(EdgeInsets(top: 6, leading: 20, bottom: 6, trailing: 16))
        .listRowSeparator(.hidden)
        .listRowBackground(isCurrent ? Color.white.opacity(0.08) : PlayerStyle.sheet)
    }

    @ViewBuilder private func autoplay(_ snapshot: PlayerSnapshot) -> some View {
        Toggle(isOn: Binding(get: { snapshot.autoplay }, set: { _ in model.toggleAutoplay() })) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Autoplay").font(.system(size: 15, weight: .semibold))
                Text("Adds similar songs to the end of the queue").font(.system(size: 12)).foregroundStyle(PlayerStyle.secondary)
            }
        }
        .listRowInsets(EdgeInsets(top: 12, leading: 20, bottom: 8, trailing: 20))
        .listRowSeparator(.hidden)
        .listRowBackground(PlayerStyle.sheet)
        if snapshot.autoplay, !snapshot.chips.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(snapshot.chips.enumerated()), id: \.offset) { index, chip in
                        Button { model.selectChip(index) } label: {
                            Text(chip.title)
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(chip.selected ? .black : .white)
                                .padding(.horizontal, 12)
                                .frame(height: 32)
                                .background(chip.selected ? Color.white : PlayerStyle.pill, in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(PressStyle())
                        .accessibilityAddTraits(chip.selected ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 20)
            }
            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 10, trailing: 0))
            .listRowSeparator(.hidden)
            .listRowBackground(PlayerStyle.sheet)
        }
    }

    private func move(from source: IndexSet, to destination: Int) {
        guard let from = source.first, let songs = model.snapshot?.items, songs.indices.contains(from) else { return }
        // SwiftUI counts the place before the song is taken out.
        model.move(songs[from], to: destination > from ? destination - 1 : destination)
    }
}

/// A small cover for lists: many at once, so not kept at full size.
private struct ArtworkThumbnail: View {
    let address: String

    var body: some View {
        let small = address.replacingOccurrences(of: "=w\\d+-h\\d+", with: "=w132-h132", options: .regularExpression)
        AsyncImage(url: URL(string: small)) { $0.resizable().scaledToFill() } placeholder: { Color(white: 0.2) }
            .accessibilityHidden(true)
    }
}
