import BinderyKit
import SwiftUI

/// A book on a shelf: its cover, and under it what it is.
struct BookCell: View {
    @Environment(AppModel.self) private var model
    @Environment(\.coverNamespace) private var covers
    let book: BookRecord

    var body: some View {
        NavigationLink(value: BookRoute(id: book.id)) {
            VStack(alignment: .leading, spacing: 8) {
                ShelfCover(book: book)
                    .coverSource(book.id, in: covers)
                VStack(alignment: .leading, spacing: 2) {
                    Text(book.title).font(.footnote.weight(.semibold)).lineLimit(2, reservesSpace: false)
                    if !book.authors.isEmpty {
                        Text(book.authorLine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .bookMenu(book)
    }
}

extension View {
    /// What can be done to a book from wherever it is shown.
    func bookMenu(_ book: BookRecord) -> some View {
        modifier(BookMenu(book: book))
    }
}

private struct BookMenu: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    let book: BookRecord

    func body(content: Content) -> some View {
        content.contextMenu {
            if book.isDownloaded {
                Button("Read", systemImage: "book") { model.read(book.id) }
                Button("Remove Download", systemImage: "trash", role: .destructive) { model.shelf.removeDownload(book.id) }
            } else if book.fileHref != nil {
                Button("Download", systemImage: "arrow.down.circle") { model.download(book.id) }
            }
            if let source = book.sourceURL.flatMap(URL.init(string:)) {
                Button("Open the Source", systemImage: "safari") { openURL(source) }
            }
        }
    }
}

/// A row of covers that scrolls sideways, edge to edge.
struct BookRail: View {
    let title: String
    let books: [BookRecord]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title2.weight(.bold)).padding(.horizontal)

            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(books) { book in
                        BookCell(book: book).frame(width: 120)
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, 16, for: .scrollContent)
            .scrollClipDisabled()
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.viewAligned)
        }
    }
}

/// Why the shelf may be out of date. A state on the screen, never a dialog: nothing here
/// stops anyone reading.
struct SyncNotice: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let rejected = model.shelf.pairing?.rejected == true
        let message = rejected
            ? "This device is no longer paired."
            : model.sync.error

        if let message {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: rejected ? "link.badge.plus" : "wifi.exclamationmark").foregroundStyle(.secondary)
                Text(message).font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
                Button(rejected ? "Pair Again" : "Try Again") {
                    if rejected { model.showingPairing = true } else { Task { await model.refresh() } }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding()
            .background(.fill.quaternary, in: .rect(cornerRadius: 20, style: .continuous))
            .padding(.horizontal)
        }
    }
}

/// The gear, and what it opens: a sheet on iPhone and iPad. A Mac has a Settings window.
struct ShelfToolbar: ToolbarContent {
    @Environment(AppModel.self) private var model
    @Binding var showingSettings: Bool

    var body: some ToolbarContent {
        #if os(macOS)
        ToolbarItem(placement: .primaryAction) {
            if model.sync.running {
                ProgressView().controlSize(.small)
            } else {
                Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") { Task { await model.refresh() } }
            }
        }
        #else
        ToolbarItem(placement: .primaryAction) {
            Button("Settings", systemImage: "gearshape") { showingSettings = true }
        }
        #endif
    }
}

extension View {
    func shelfToolbar() -> some View { modifier(ShelfToolbarModifier()) }
}

private struct ShelfToolbarModifier: ViewModifier {
    @State private var showingSettings = false

    func body(content: Content) -> some View {
        content
            .toolbar { ShelfToolbar(showingSettings: $showingSettings) }
            #if os(iOS)
            .sheet(isPresented: $showingSettings) {
                NavigationStack {
                    SettingsView()
                        .navigationTitle("Settings")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done", systemImage: "checkmark") { showingSettings = false }
                            }
                        }
                }
            }
            #endif
    }
}

extension BookRecord {
    /// The summary as the source gave it — often HTML — as plain paragraphs.
    var plainSummary: String? {
        guard var text = summary, !text.isEmpty else { return nil }
        text = text.replacing(/<\s*(br|\/p|\/div|\/li|\/h[1-6])\s*\/?>/.ignoresCase(), with: "\n")
        text = text.replacing(/<[^>]+>/, with: "")
        for (entity, character) in ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'", "&nbsp;": " ", "&mdash;": "—", "&ndash;": "–", "&hellip;": "…", "&rsquo;": "’", "&lsquo;": "‘", "&rdquo;": "”", "&ldquo;": "“"] {
            text = text.replacing(entity, with: character)
        }
        let paragraphs = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return paragraphs.isEmpty ? nil : paragraphs.joined(separator: "\n\n")
    }
}
