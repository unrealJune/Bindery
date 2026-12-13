import BinderyKit
import SwiftUI

enum ShelfFilter: String, CaseIterable, Identifiable {
    case all = "All Books", new = "New Chapters", unread = "Unread", offline = "On This Device"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .all: "books.vertical"
        case .new: "sparkles"
        case .unread: "circle"
        case .offline: "arrow.down.circle"
        }
    }
}

enum ShelfSort: String, CaseIterable, Identifiable {
    case title = "Title", author = "Author", added = "Recently Added", updated = "Recently Updated"
    var id: Self { self }
}

/// The whole shelf, or the part of it under one tag.
struct LibraryView: View {
    @Environment(AppModel.self) private var model
    let tag: String?

    @AppStorage("shelf.sort") private var sort = ShelfSort.title
    @State private var filter = ShelfFilter.all
    @State private var pickedTag: String?

    private var books: [BookRecord] {
        let activeTag = tag ?? pickedTag
        let filtered = model.shelf.books.filter { book in
            if let activeTag, !book.tags.contains(activeTag) { return false }
            switch filter {
            case .all: return true
            case .new: return book.hasNewContent
            case .unread: return model.progress(book) == nil
            case .offline: return book.isDownloaded
            }
        }
        switch sort {
        case .title: return filtered
        case .author: return filtered.sorted { $0.authorLine.localizedStandardCompare($1.authorLine) == .orderedAscending }
        case .added: return filtered.sorted { $0.addedAt > $1.addedAt }
        case .updated: return filtered.sorted { $0.updatedAt > $1.updatedAt }
        }
    }

    var body: some View {
        let books = books

        ScrollView {
            LazyVStack(spacing: 16) {
                SyncNotice()
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 170), spacing: 16, alignment: .top)], spacing: 22) {
                    ForEach(books) { BookCell(book: $0) }
                }
                .padding(.horizontal, 20)
            }
            .padding(.vertical, 12)
            .animation(.smooth, value: books.map(\.id))
        }
        .overlay {
            if books.isEmpty {
                if model.shelf.books.isEmpty {
                    ContentUnavailableView("Your shelf is empty", systemImage: "books.vertical",
                                           description: Text("Add a book in Bindery and it will appear here."))
                } else {
                    ContentUnavailableView("Nothing matches", systemImage: "line.3.horizontal.decrease.circle",
                                           description: Text("Try a different filter."))
                }
            }
        }
        .refreshable { await model.refresh() }
        .navigationTitle(tag ?? pickedTag ?? "Library")
        .navigationSubtitle(books.count == 1 ? "1 book" : "\(books.count) books")
        .toolbar {
            ToolbarItem(placement: .secondaryAction) {
                Menu("Filter and Sort", systemImage: filter == .all && pickedTag == nil ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill") {
                    Picker("Show", selection: $filter) {
                        ForEach(ShelfFilter.allCases) { Label($0.rawValue, systemImage: $0.symbol).tag($0) }
                    }
                    Picker("Sort By", selection: $sort) {
                        ForEach(ShelfSort.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.menu)
                    if tag == nil, !model.tags.isEmpty {
                        Picker("Tag", selection: $pickedTag) {
                            Text("Any Tag").tag(String?.none)
                            ForEach(model.tags, id: \.name) { Text($0.name).tag(String?.some($0.name)) }
                        }
                        .pickerStyle(.menu)
                    }
                }
            }
        }
        .shelfToolbar()
    }
}

/// Search is a place of its own: on iPhone the tab bar's search button opens into the field.
struct SearchView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""

    var body: some View {
        let results = model.search(query)

        List {
            if query.isEmpty {
                let tags = model.tags.prefix(24)
                if !tags.isEmpty {
                    Section("Browse by Tag") {
                        ForEach(tags, id: \.name) { tag in
                            Button {
                                query = tag.name
                            } label: {
                                LabeledContent {
                                    Text(tag.count, format: .number)
                                } label: {
                                    Label(tag.name, systemImage: "tag")
                                }
                            }
                            .foregroundStyle(.primary)
                        }
                    }
                }
            } else {
                ForEach(results) { book in
                    NavigationLink(value: BookRoute(id: book.id)) {
                        HStack(spacing: 14) {
                            CoverView(book: book, titled: false).frame(width: 44)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(book.title).font(.body.weight(.medium)).lineLimit(2)
                                Text(book.authorLine).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            if let progress = model.progress(book), progress > 0.005 {
                                Text("\(Int((progress * 100).rounded()))%").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .bookMenu(book)
                }
            }
        }
        .overlay {
            if !query.isEmpty, results.isEmpty { ContentUnavailableView.search(text: query) }
        }
        .navigationTitle("Search")
        .searchable(text: $query, prompt: "Titles, authors, tags")
    }
}
