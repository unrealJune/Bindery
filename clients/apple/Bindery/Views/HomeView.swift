import BinderyKit
import SwiftUI

/// Reading Now: the book in hand, then what is new, then what was read lately.
struct HomeView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let current = model.current
        let fresh = model.withNewChapters.filter { $0.id != current?.id }
        let recent = model.recentlyRead.filter { $0.id != current?.id }

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 26) {
                SyncNotice()

                if let current {
                    ContinueHero(book: current)
                }
                if !fresh.isEmpty {
                    BookRail(title: "New Chapters", books: fresh)
                }
                if !recent.isEmpty {
                    BookRail(title: "Recently Read", books: Array(recent.prefix(18)))
                }
                if !model.shelf.books.isEmpty {
                    BookRail(title: "Recently Added", books: model.recentlyAdded)
                }
            }
            .padding(.vertical, 12)
        }
        .overlay {
            if model.shelf.books.isEmpty {
                if model.sync.running {
                    ProgressView("Fetching your shelf…")
                } else {
                    ContentUnavailableView(
                        "Your shelf is empty", systemImage: "books.vertical",
                        description: Text("Add a book in Bindery and it will appear here, downloaded and ready to read offline.")
                    )
                }
            }
        }
        .refreshable { await model.refresh() }
        .navigationTitle(model.shelf.pairing?.accountName.map { "\($0)’s Shelf" } ?? "Reading Now")
        .shelfToolbar()
    }
}

/// The one thing this screen is for: getting back into the book.
private struct ContinueHero: View {
    @Environment(AppModel.self) private var model
    @Environment(\.coverNamespace) private var covers
    let book: BookRecord

    var body: some View {
        let progress = model.progress(book) ?? 0

        HStack(alignment: .center, spacing: 18) {
            NavigationLink(value: BookRoute(id: book.id)) {
                CoverView(book: book)
                    .frame(width: 118)
                    .shadow(color: .black.opacity(0.35), radius: 14, y: 8)
                    .coverSource(book.id, in: covers)
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 6) {
                Text(book.hasNewContent ? "NEW CHAPTERS" : "CONTINUE READING")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white.opacity(0.75))
                Text(book.title)
                    .font(.system(.title2, design: .serif, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(3)
                if !book.authors.isEmpty {
                    Text(book.authorLine).font(.subheadline).foregroundStyle(.white.opacity(0.8)).lineLimit(1)
                }

                Spacer(minLength: 8)

                ProgressView(value: progress).tint(.white)
                HStack {
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                    Spacer()
                    Button {
                        model.read(book.id)
                    } label: {
                        Label(progress > 0.005 ? "Continue" : "Start", systemImage: "book.pages.fill")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 4)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .foregroundStyle(.white)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(18)
        .frame(maxWidth: 640)
        .background {
            // The cover, out of focus: every book lights its own card.
            CoverBackdrop(book: book)
                .blur(radius: 40)
                .scaleEffect(1.4)
                .overlay(.black.opacity(0.38))
        }
        .clipShape(.rect(cornerRadius: 30, style: .continuous))
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .bookMenu(book)
    }
}
