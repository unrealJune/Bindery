import BinderyKit
import SwiftUI

/// The table of contents, nested as the book nests it, with a search of the whole book.
///
/// Sections open and close; the one you are reading in is open, and marked. Typing in the
/// search field searches every chapter's text and lists each place, with the words around
/// it; choosing one goes there and selects it on the page.
struct ContentsList: View {
    @Bindable var reader: ReaderModel
    let done: () -> Void

    @State private var open: Set<Int> = []
    @State private var marked = false

    var body: some View {
        let current = reader.epub?.tocIndex(at: reader.place.spineIndex)

        NavigationStack {
            ScrollViewReader { scroll in
                List {
                    if reader.searchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
                        if marked {
                            HighlightRows(reader: reader, done: done)
                        } else {
                            contents(reader.epub?.tocTree ?? [], current: current)
                        }
                    } else {
                        results
                    }
                }
                .listStyle(.plain)
                // Over the list rather than in it: a long contents opens scrolled to here.
                .safeAreaInset(edge: .top, spacing: 0) {
                    if reader.searchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
                        Picker("Show", selection: $marked) {
                            Text("Contents").tag(false)
                            Text("Highlights").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                    }
                }
                .onAppear {
                    guard let current, let epub = reader.epub else { return }
                    open.formUnion(epub.tocAncestors(of: current))
                    Task { @MainActor in scroll.scrollTo(current, anchor: .center) }
                }
            }
            .searchable(text: $reader.searchQuery, placement: searchPlacement, prompt: "Search This Book")
            .overlay {
                if reader.searchQuery.isEmpty, marked {
                    if reader.highlights.isEmpty {
                        ContentUnavailableView("No Highlights", systemImage: "highlighter", description: Text("Select some text in the book, then choose Highlight."))
                            .allowsHitTesting(false)
                    }
                } else if reader.searchQuery.isEmpty, reader.epub?.toc.isEmpty ?? true {
                    ContentUnavailableView("No Contents", systemImage: "list.bullet", description: Text("Search finds any words in the book."))
                }
            }
            .navigationTitle("Contents")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
    }

    private var searchPlacement: SearchFieldPlacement {
        #if os(iOS)
        .navigationBarDrawer(displayMode: .always)
        #else
        .automatic
        #endif
    }

    // ------------------------------------------------------------------ contents

    private func contents(_ nodes: [TocNode], current: Int?) -> some View {
        ForEach(nodes) { node in
            ContentsRow(node: node, current: current, open: $open) { entry in
                reader.jump(entry.spineIndex, 0, anchor: entry.fragment)
                done()
            }
        }
    }

    // ------------------------------------------------------------------ search

    @ViewBuilder
    private var results: some View {
        let query = reader.searchQuery.trimmingCharacters(in: .whitespaces)
        let titled = (reader.epub?.toc ?? []).filter { $0.title.localizedCaseInsensitiveContains(query) }

        if !titled.isEmpty {
            Section("Chapters") {
                ForEach(titled) { entry in
                    Button {
                        reader.jump(entry.spineIndex, 0, anchor: entry.fragment)
                        done()
                    } label: {
                        Label(entry.title, systemImage: "list.bullet.indent").contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
        }

        Section {
            ForEach(reader.searchHits) { hit in
                Button {
                    reader.show(hit)
                    done()
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(reader.epub?.chapterTitle(at: hit.spineIndex) ?? "Section \(hit.spineIndex + 1)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(snippet(hit)).font(.subheadline).lineLimit(3)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        } header: {
            HStack(spacing: 6) {
                Text(header(query))
                if reader.searching { ProgressView().controlSize(.mini) }
            }
        }

        if !reader.searching, reader.searchHits.isEmpty, titled.isEmpty, query.count >= 2 {
            ContentUnavailableView.search(text: query).listRowSeparator(.hidden)
        }
    }

    private func header(_ query: String) -> String {
        if query.count < 2 { return "Type a little more" }
        if reader.searching && reader.searchHits.isEmpty { return "Searching" }
        let count = reader.searchHits.count
        return count >= 500 ? "500+ Results in the Book" : count == 1 ? "1 Result in the Book" : "\(count) Results in the Book"
    }

    private func snippet(_ hit: SearchHit) -> AttributedString {
        var out = AttributedString(hit.snippet[..<hit.match.lowerBound])
        var match = AttributedString(hit.snippet[hit.match])
        match.inlinePresentationIntent = .stronglyEmphasized
        match.foregroundColor = .accentColor
        out += match
        out += AttributedString(hit.snippet[hit.match.upperBound...])
        return out
    }
}

/// One entry, and, when it is open, the entries inside it.
private struct ContentsRow: View {
    let node: TocNode
    let current: Int?
    @Binding var open: Set<Int>
    let choose: (TocEntry) -> Void

    var body: some View {
        let isCurrent = node.id == current
        let isOpen = open.contains(node.id)

        HStack(spacing: 4) {
            Button { choose(node.entry) } label: {
                HStack {
                    Text(node.entry.title)
                        .fontWeight(isCurrent ? .semibold : node.entry.depth == 0 ? .medium : .regular)
                        .foregroundStyle(isCurrent ? AnyShapeStyle(.tint) : node.entry.depth == 0 ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                    Spacer(minLength: 6)
                    if isCurrent { Image(systemName: "bookmark.fill").font(.caption).foregroundStyle(.tint) }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            if !node.children.isEmpty {
                Button {
                    withAnimation(.smooth(duration: 0.25)) {
                        if isOpen { open.remove(node.id) } else { open.insert(node.id) }
                    }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .frame(width: 36, height: 32)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isOpen ? "Close \(node.entry.title)" : "Open \(node.entry.title)")
            }
        }
        .padding(.leading, CGFloat(node.entry.depth) * 16)
        .id(node.id)

        if isOpen {
            ForEach(node.children) { child in
                ContentsRow(node: child, current: current, open: $open, choose: choose)
            }
        }
    }
}
