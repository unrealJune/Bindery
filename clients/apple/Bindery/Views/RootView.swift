import BinderyKit
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model

        Group {
            if model.shelf.pairing == nil {
                PairView(request: model.pairRequest, canCancel: false)
            } else {
                #if os(macOS)
                // On a Mac the book takes the shelf's place in the window, and the shelf is
                // where it was left when the book is closed.
                if let session = model.reading {
                    NavigationStack { ReaderScreen(bookID: session.id) }.id(session.id)
                } else {
                    MainTabs()
                }
                #else
                MainTabs()
                #endif
            }
        }
        .animation(.smooth, value: model.shelf.pairing == nil)
        .sheet(isPresented: Binding(get: { model.showingPairing && model.shelf.pairing != nil }, set: { model.showingPairing = $0 })) {
            PairView(request: model.pairRequest, canCancel: true)
                #if os(macOS)
                .frame(width: 460, height: 560)
                #endif
        }
        #if os(iOS)
        .fullScreenCover(item: $model.reading) { session in
            ReaderScreen(bookID: session.id)
        }
        #endif
        #if os(macOS)
        // Being sent to a book's page closes the book that had the window.
        .onChange(of: model.revealBook) { _, id in
            guard id != nil, model.reading != nil else { return }
            model.tab = .library
            model.reading = nil
        }
        #endif
        .alert("Bindery", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("OK") { model.notice = nil }
        } message: {
            Text(model.notice ?? "")
        }
    }
}

enum AppTab: Hashable {
    case home, library, search
    case tag(String)
}

struct BookRoute: Hashable { let id: String }

/// The app's places. A tab bar on iPhone — floating glass, shrinking as the shelf scrolls
/// under it, with what you were reading riding along above — and a sidebar on iPad and Mac,
/// where the tags get room of their own.
struct MainTabs: View {
    @Environment(AppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    var body: some View {
        @Bindable var model = model
        let tags = Array(model.tags.prefix(14))

        TabView(selection: $model.tab) {
            Tab("Reading Now", systemImage: "book", value: AppTab.home) {
                BookStack(tab: .home) { HomeView() }
            }
            Tab("Library", systemImage: "books.vertical", value: AppTab.library) {
                BookStack(tab: .library) { LibraryView(tag: nil) }
            }
            Tab(value: AppTab.search, role: .search) {
                BookStack(tab: .search) { SearchView() }
            }
            // Tags get places of their own where there is a sidebar to put them in; on an
            // iPhone they are a filter in the library instead.
            if sizeClass != .compact {
                TabSection("Tags") {
                    ForEach(tags, id: \.name) { tag in
                        Tab(tag.name, systemImage: "tag", value: AppTab.tag(tag.name)) {
                            BookStack(tab: .tag(tag.name)) { LibraryView(tag: tag.name) }
                        }
                    }
                }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        #if os(iOS)
        .tabBarMinimizeBehavior(.onScrollDown)
        .tabViewBottomAccessory(isEnabled: model.current != nil) {
            if let book = model.current { ContinueAccessory(book: book) }
        }
        #endif
        .onChange(of: model.revealBook) { _, id in
            if id != nil { model.tab = .library }
        }
    }
}

/// A navigation stack that knows how to show a book, with the cover growing into its page.
struct BookStack<Root: View>: View {
    @Environment(AppModel.self) private var model
    @Namespace private var covers
    let tab: AppTab
    @ViewBuilder var root: Root

    /// Kept in the model, so the place survives the reader taking the window on a Mac.
    private var path: Binding<[BookRoute]> {
        Binding(get: { model.paths[tab] ?? [] }, set: { model.paths[tab] = $0 })
    }

    var body: some View {
        NavigationStack(path: path) {
            root
                .navigationDestination(for: BookRoute.self) { route in
                    BookDetailView(bookID: route.id)
                        #if os(iOS)
                        .navigationTransition(.zoom(sourceID: route.id, in: covers))
                        #endif
                }
        }
        .environment(\.coverNamespace, covers)
        .onChange(of: model.revealBook, initial: true) { _, id in
            guard let id, model.shelf.book(id) != nil else { return }
            path.wrappedValue = [BookRoute(id: id)]
            model.revealBook = nil
        }
    }
}

extension EnvironmentValues {
    @Entry var coverNamespace: Namespace.ID?
}

extension View {
    /// Marks a cover as the thing its book's page grows out of.
    @ViewBuilder
    func coverSource(_ id: String, in namespace: Namespace.ID?) -> some View {
        #if os(iOS)
        if let namespace { matchedTransitionSource(id: id, in: namespace) } else { self }
        #else
        self
        #endif
    }
}

/// What you were reading, riding above the tab bar: one tap from the page you left.
struct ContinueAccessory: View {
    @Environment(AppModel.self) private var model
    let book: BookRecord

    var body: some View {
        Button {
            model.read(book.id)
        } label: {
            HStack(spacing: 10) {
                CoverView(book: book, titled: false)
                    .frame(height: 34)
                    .clipShape(.rect(cornerRadius: 4, style: .continuous))

                VStack(alignment: .leading, spacing: 1) {
                    Text(book.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(book.hasNewContent ? "New chapters" : "\(Int(((model.progress(book) ?? 0) * 100).rounded()))% · Continue reading")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "book.pages.fill").foregroundStyle(.tint)
            }
            .padding(.horizontal, 14)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Continue reading \(book.title)")
    }
}
