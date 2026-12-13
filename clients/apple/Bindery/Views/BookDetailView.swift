import BinderyKit
import SwiftUI

struct BookDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    let bookID: String

    var body: some View {
        if let book = model.shelf.book(bookID) {
            content(book)
        } else {
            // It left the shelf while its page was open.
            ContentUnavailableView("This book is no longer on your shelf", systemImage: "book.closed")
                .onAppear { dismiss() }
        }
    }

    private func content(_ book: BookRecord) -> some View {
        let progress = model.progress(book)
        let downloading = model.sync.downloads[book.id]

        return ScrollView {
            VStack(spacing: 22) {
                header(book)

                actions(book, progress: progress, downloading: downloading)
                    .frame(maxWidth: 420)

                facts(book)

                if let summary = book.plainSummary {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("About").font(.title3.weight(.bold))
                        Text(summary).font(.body).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    .frame(maxWidth: 640, alignment: .leading)
                }

                if !book.tags.isEmpty {
                    FlowLayout(spacing: 8) {
                        ForEach(book.tags, id: \.self) { tag in
                            Text(tag)
                                .font(.footnote.weight(.medium))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(.fill.tertiary, in: .capsule)
                        }
                    }
                    .frame(maxWidth: 640, alignment: .leading)
                }
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 40)
            .frame(maxWidth: .infinity)
        }
        .background {
            // The cover's colours, washed up behind the page and under the glass above it.
            CoverBackdrop(book: book)
                .blur(radius: 80)
                .scaleEffect(1.3)
                .opacity(0.38)
                .ignoresSafeArea()
        }
        .navigationTitle(book.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu("More", systemImage: "ellipsis") {
                    if book.isDownloaded {
                        Button("Remove Download", systemImage: "trash", role: .destructive) { model.shelf.removeDownload(book.id) }
                    }
                    if let source = book.sourceURL.flatMap(URL.init(string:)) {
                        Button("Open the Source", systemImage: "safari") { openURL(source) }
                        ShareLink(item: source)
                    }
                }
            }
        }
    }

    private func header(_ book: BookRecord) -> some View {
        VStack(spacing: 14) {
            CoverView(book: book)
                .frame(maxWidth: 210)
                .shadow(color: .black.opacity(0.35), radius: 22, y: 14)
                .padding(.top, 8)

            VStack(spacing: 4) {
                Text(book.title)
                    .font(.system(.title, design: .serif, weight: .bold))
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                if !book.authors.isEmpty {
                    Text(book.authorLine).font(.title3).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                if let series = book.seriesName {
                    Text(book.seriesIndex.map { "\(series) · Book \($0.formatted())" } ?? series)
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    @ViewBuilder
    private func actions(_ book: BookRecord, progress: Double?, downloading: Double?) -> some View {
        if let downloading {
            VStack(spacing: 8) {
                ProgressView(value: downloading)
                Text("Downloading… \(Int((downloading * 100).rounded()))%").font(.footnote).foregroundStyle(.secondary)
            }
        } else if book.isDownloaded {
            VStack(spacing: 10) {
                Button {
                    model.read(book.id)
                } label: {
                    Label(readLabel(book, progress), systemImage: "book.pages.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)

                if let progress, progress > 0.005 {
                    ProgressView(value: progress).padding(.horizontal, 24)
                }
                if book.needsDownload {
                    Text("A newer file is on the server and will arrive at the next sync.")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
        } else if book.fileHref != nil {
            VStack(spacing: 10) {
                Button {
                    model.download(book.id)
                } label: {
                    Label(book.remoteSize > 0 ? "Download · \(book.remoteSize.formatted(.byteCount(style: .file)))" : "Download", systemImage: "arrow.down.circle.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)

                if book.downloadFailed {
                    Text("The last download didn't finish. It will be tried again at the next sync.")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
        } else {
            Label("The server has no EPUB for this book.", systemImage: "doc.questionmark")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func readLabel(_ book: BookRecord, _ progress: Double?) -> String {
        if let progress, progress > 0.005 { return "Continue · \(Int((progress * 100).rounded()))%" }
        return "Start Reading"
    }

    private func facts(_ book: BookRecord) -> some View {
        let position = model.shelf.position(book.id)
        var items = [(String, String, String)]()
        if let chapters = book.chapters { items.append(("list.number", "Chapters", chapters.formatted())) }
        if book.updatedAt != .distantPast { items.append(("clock.arrow.circlepath", "Updated", book.updatedAt.formatted(.relative(presentation: .named)))) }
        if book.remoteSize > 0 { items.append(("internaldrive", "Size", book.remoteSize.formatted(.byteCount(style: .file)))) }
        if let position { items.append(("bookmark", position.deviceName.map { "Read on \($0)" } ?? "Last read", position.readAt.formatted(.relative(presentation: .named)))) }

        return HStack(alignment: .top, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                if index > 0 { Divider().frame(height: 38) }
                VStack(spacing: 4) {
                    Image(systemName: item.0).font(.callout).foregroundStyle(.tint)
                    Text(item.2).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
                    Text(item.1).font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 4)
            }
        }
        .padding(.vertical, 14)
        .frame(maxWidth: 640)
        .background(.fill.quaternary, in: .rect(cornerRadius: 20, style: .continuous))
        .opacity(items.isEmpty ? 0 : 1)
    }
}

/// Chips that wrap like words.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal.width ?? .infinity, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, origin) in zip(subviews, arrange(bounds.width, subviews).origins) {
            subview.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: .unspecified)
        }
    }

    private func arrange(_ width: CGFloat, _ subviews: Subviews) -> (size: CGSize, origins: [CGPoint]) {
        var origins = [CGPoint]()
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return (CGSize(width: widest, height: y + rowHeight), origins)
    }
}
