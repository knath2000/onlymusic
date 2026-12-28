import CoreImage
import SwiftUI

/// Loads covers and finds the colour behind the full player. Keeps the last few.
@MainActor
final class ArtworkStore {
    struct Artwork {
        let image: UIImage
        /// The cover's average colour, dark enough for white text.
        let tint: Color
    }

    static let shared = ArtworkStore()

    private final class Entry {
        let artwork: Artwork
        init(_ artwork: Artwork) { self.artwork = artwork }
    }

    private let cache: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 24
        return cache
    }()

    func cached(_ address: String) -> Artwork? { cache.object(forKey: address as NSString)?.artwork }

    func load(_ address: String) async -> Artwork? {
        if let known = cached(address) { return known }
        guard let url = URL(string: Self.sharp(address)), url.scheme == "https",
              let (data, _) = try? await URLSession.shared.data(from: url),
              let (image, tint) = await Self.read(data) else { return nil }
        let artwork = Artwork(image: image, tint: Color(red: tint.x, green: tint.y, blue: tint.z))
        cache.setObject(Entry(artwork), forKey: address as NSString)
        return artwork
    }

    /// The address names its size, and the queue's covers are too small for the full player.
    nonisolated static func sharp(_ address: String) -> String {
        address.replacingOccurrences(of: "=w\\d+-h\\d+", with: "=w1000-h1000", options: .regularExpression)
    }

    @concurrent private nonisolated static func read(_ data: Data) async -> (UIImage, SIMD3<Double>)? {
        guard let image = UIImage(data: data), let input = CIImage(data: data) else { return nil }
        let average = input.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: input.extent)])
        var pixel = [UInt8](repeating: 0, count: 4)
        CIContext(options: [.workingColorSpace: NSNull()]).render(
            average, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBA8, colorSpace: nil)
        let color = SIMD3(Double(pixel[0]), Double(pixel[1]), Double(pixel[2])) / 255
        let brightest = max(color.max(), 0.01)
        return (await image.byPreparingForDisplay() ?? image, color * min(1, 0.32 / brightest))
    }
}

/// A square cover, with a placeholder until it is there.
struct ArtworkView: View {
    let address: String
    var onLoad: (ArtworkStore.Artwork) -> Void = { _ in }
    @State private var loaded: (address: String, artwork: ArtworkStore.Artwork)?

    private var artwork: ArtworkStore.Artwork? {
        loaded?.address == address ? loaded?.artwork : ArtworkStore.shared.cached(address)
    }

    var body: some View {
        Color(white: 0.16)
            .overlay {
                if let artwork {
                    Image(uiImage: artwork.image).resizable().scaledToFill()
                } else {
                    PlayerIcon("song", size: 28).foregroundStyle(Color(white: 0.4))
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipped()
            .accessibilityHidden(true)
            .task(id: address) {
                guard let artwork = await ArtworkStore.shared.load(address), !Task.isCancelled else { return }
                loaded = (address, artwork)
                onLoad(artwork)
            }
    }
}
