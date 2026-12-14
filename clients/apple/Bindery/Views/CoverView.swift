import BinderyKit
import ImageIO
import SwiftUI

/// A book's cover from the device, or — for the many web serials that have none — a jacket
/// made from its title: a colour and a shape chosen by the book, so it is the same every time.
struct CoverView: View {
    @Environment(AppModel.self) private var model
    let book: BookRecord
    var titled = true

    @State private var image: CGImage?

    var body: some View {
        Color.clear
            .aspectRatio(2 / 3, contentMode: .fit)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                } else {
                    Jacket(book: book, titled: titled)
                }
            }
            .clipShape(.rect(cornerRadius: 8, style: .continuous))
            .overlay {
                // The lit edge of a printed cover.
                RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 0.5)
            }
            .task(id: book.coverRevision) {
                image = await CoverCache.shared.image(for: model.shelf.coverURL(for: book), key: "\(book.id)-\(book.coverRevision ?? "")")
            }
            .accessibilityHidden(true)
    }
}

/// A book's colours with no edges: its cover stretched over whatever it is given, to be
/// blurred behind a card or a page.
struct CoverBackdrop: View {
    @Environment(AppModel.self) private var model
    let book: BookRecord
    @State private var image: CGImage?

    var body: some View {
        let palette = Jacket.palettes[Int(book.id.stableHash % 8)]

        Rectangle()
            .fill(LinearGradient(colors: [palette.1, palette.0], startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay {
                if let image { Image(decorative: image, scale: 1).resizable().scaledToFill() }
            }
            .clipped()
            .task(id: book.coverRevision) {
                image = await CoverCache.shared.image(for: model.shelf.coverURL(for: book), key: "\(book.id)-\(book.coverRevision ?? "")")
            }
            .accessibilityHidden(true)
    }
}

private struct Jacket: View {
    let book: BookRecord
    let titled: Bool

    static let palettes: [(Color, Color)] = [
        // One hue family, as in Bindery itself: the ocean, from the shallows to the deep.
        (Color(red: 0.05, green: 0.35, blue: 0.38), Color(red: 0.18, green: 0.56, blue: 0.58)),
        (Color(red: 0.08, green: 0.17, blue: 0.24), Color(red: 0.25, green: 0.42, blue: 0.50)),
        (Color(red: 0.14, green: 0.27, blue: 0.40), Color(red: 0.40, green: 0.65, blue: 0.85)),
        (Color(red: 0.09, green: 0.30, blue: 0.26), Color(red: 0.30, green: 0.60, blue: 0.50)),
        (Color(red: 0.04, green: 0.09, blue: 0.12), Color(red: 0.07, green: 0.42, blue: 0.45)),
        (Color(red: 0.22, green: 0.40, blue: 0.42), Color(red: 0.50, green: 0.72, blue: 0.68)),
        (Color(red: 0.10, green: 0.20, blue: 0.38), Color(red: 0.30, green: 0.50, blue: 0.72)),
        (Color(red: 0.18, green: 0.25, blue: 0.30), Color(red: 0.44, green: 0.54, blue: 0.58)),
    ]

    var body: some View {
        let seed = book.id.stableHash
        let palette = Self.palettes[Int(seed % 8)]

        GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .bottomLeading) {
                LinearGradient(colors: [palette.1, palette.0], startPoint: .topLeading, endPoint: .bottomTrailing)

                // The shape is most of the jacket and runs off its corner, the way a printed one would.
                ornament(Int((seed / 8) % 5))
                    .fill(.white.opacity(0.16))
                    .frame(width: width * 0.95, height: width * 0.95)
                    .position(x: width * 0.82, y: width * 0.30)

                if titled {
                    Text(book.title)
                        .font(.system(size: max(11, width * 0.115), weight: .semibold, design: .serif))
                        .foregroundStyle(.white)
                        .lineLimit(4)
                        .multilineTextAlignment(.leading)
                        .padding(width * 0.09)
                }
            }
        }
    }

    private func ornament(_ index: Int) -> AnyShape {
        switch index {
        case 0: AnyShape(Circle())
        case 1: AnyShape(RoundedRectangle(cornerRadius: 28, style: .continuous).rotation(.degrees(18)))
        case 2: AnyShape(Capsule().rotation(.degrees(-35)))
        case 3: AnyShape(Star(points: 9, inset: 0.82))
        default: AnyShape(Star(points: 4, inset: 0.55))
        }
    }
}

private nonisolated struct Star: Shape {
    let points: Int
    let inset: CGFloat

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        var path = Path()
        for step in 0..<(points * 2) {
            let angle = CGFloat(step) * .pi / CGFloat(points) - .pi / 2
            let r = step.isMultiple(of: 2) ? radius : radius * inset
            let point = CGPoint(x: center.x + cos(angle) * r, y: center.y + sin(angle) * r)
            if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
        return path
    }
}

extension String {
    /// The same on every launch and every device, unlike `hashValue`.
    var stableHash: UInt64 {
        utf8.reduce(14_695_981_039_346_656_037) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
    }
}

/// Covers are served as stored — sometimes several megabytes — so they are decoded once,
/// small, off the main thread.
actor CoverCache {
    static let shared = CoverCache()
    private let cache = NSCache<NSString, CGImage>()

    func image(for url: URL?, key: String) -> CGImage? {
        guard let url else { return nil }
        if let hit = cache.object(forKey: key as NSString) { return hit }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 900, kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        cache.setObject(image, forKey: key as NSString)
        return image
    }
}

/// A cover as it sits on a shelf: with its shadow, and what the device knows about it.
struct ShelfCover: View {
    @Environment(AppModel.self) private var model
    let book: BookRecord

    var body: some View {
        let downloading = model.sync.downloads[book.id]

        CoverView(book: book)
            .overlay(alignment: .topLeading) {
                if book.hasNewContent {
                    Text("New")
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color("Ocean"), in: .capsule)
                        .foregroundStyle(.white)
                        .padding(6)
                }
            }
            .overlay(alignment: .topTrailing) {
                Group {
                    if let downloading {
                        ProgressView(value: downloading).progressViewStyle(.circular).controlSize(.small).tint(.white)
                    } else if book.downloadFailed {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.white)
                    } else if !book.isDownloaded {
                        Image(systemName: "icloud.and.arrow.down").foregroundStyle(.white)
                    }
                }
                .font(.caption.weight(.semibold))
                .padding(6)
                .background(.black.opacity(0.45), in: .circle)
                .padding(6)
                .opacity(downloading != nil || book.downloadFailed || !book.isDownloaded ? 1 : 0)
            }
            .overlay(alignment: .bottom) {
                if let progress = model.progress(book), progress > 0.005, progress < 0.995 {
                    ProgressView(value: progress)
                        .tint(.white)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 7)
                        .shadow(radius: 2)
                }
            }
            .shadow(color: .black.opacity(0.22), radius: 8, y: 5)
    }
}
