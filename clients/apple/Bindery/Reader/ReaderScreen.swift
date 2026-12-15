import BinderyKit
import SwiftUI

/// The reader for one book: full screen on iPhone and iPad, a window on a Mac.
struct ReaderScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let bookID: String

    @State private var reader: ReaderModel?

    var body: some View {
        ZStack {
            if let reader {
                switch reader.phase {
                case .loading:
                    ProgressView()
                case .failed(let message):
                    ContentUnavailableView {
                        Label("This book could not be opened", systemImage: "book.closed")
                    } description: {
                        Text(message)
                    } actions: {
                        Button("Back to the Shelf") { dismiss() }.buttonStyle(.glassProminent).tint(Color("Ocean"))
                    }
                case .ready:
                    ReaderContent(reader: reader)
                }
            }
        }
        .task {
            guard reader == nil else { return }
            let opened = ReaderModel(bookID: bookID, app: model)
            reader = opened
            await opened.open()
        }
        .onDisappear { reader?.close() }
    }
}

private struct ReaderContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @Bindable var reader: ReaderModel

    @State private var showingContents = false
    @State private var showingText = false

    var body: some View {
        let settings = model.shelf.readerSettings
        let palette = ReaderPalette.of(settings.theme, system: systemScheme)

        GeometryReader { proxy in
            let insets = proxy.safeAreaInsets

            ZStack {
                palette.backgroundColor.ignoresSafeArea()

                page(settings, palette)
                    .ignoresSafeArea()

                // A chapter being laid out is covered, not hidden: a web view that is not
                // on screen does not run the frames its layout waits for.
                palette.backgroundColor
                    .ignoresSafeArea()
                    .opacity(reader.chapterShown ? 0 : 1)
                    .allowsHitTesting(false)

                chrome(TopLayout(insets.top))

                ReaderFoot(reader: reader, palette: palette, paged: settings.paginated)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, max(insets.bottom, 10) - 4)
                    .ignoresSafeArea(edges: .bottom)
            }
            .onChange(of: Appearance(settings: settings, palette: palette, top: TopLayout(insets.top).textTop, bottom: insets.bottom), initial: true) { _, appearance in
                appearance.apply(to: reader.web)
                reader.begin()
            }
        }
        .preferredColorScheme(settings.theme == .system ? nil : palette.scheme)
        #if os(iOS)
        // The controls sit beside the Dynamic Island, where the status bar would be.
        .statusBarHidden(true)
        .persistentSystemOverlays(reader.chromeShown ? .automatic : .hidden)
        .sheet(isPresented: $showingContents) {
            ContentsList(reader: reader) { showingContents = false }
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showingText) {
            TextSettingsPanel()
                .presentationDetents([.height(500), .large])
                .presentationBackgroundInteraction(.enabled(upThrough: .height(500)))
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = settings.keepScreenOn }
        .onChange(of: settings.keepScreenOn) { _, on in UIApplication.shared.isIdleTimerDisabled = on }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        #else
        .navigationTitle(reader.title)
        .navigationSubtitle(reader.chapterTitle ?? "")
        .toolbar { macToolbar }
        #endif
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { reader.flush() }
        }
        .onAppear {
            reader.openExternal = { openURL($0) }
            #if os(macOS)
            reader.web.webView.window?.makeFirstResponder(reader.web.webView)
            #endif
        }
    }

    /// The book's pages: paper that curls, or the web view turning its own.
    @ViewBuilder
    private func page(_ settings: ReaderSettings, _ palette: ReaderPalette) -> some View {
        #if os(iOS)
        if settings.pageTurn == .curl {
            PageCurlView(curl: reader.curl, paper: palette.backgroundColor)
        } else {
            ReaderWebView(web: reader.web)
        }
        #else
        ReaderWebView(web: reader.web)
        #endif
    }

    // ------------------------------------------------------------------ controls

    /// The controls, in the space above the text: they never cover the book.
    private func chrome(_ layout: TopLayout) -> some View {
        VStack(spacing: 10) {
            #if os(iOS)
            if reader.chromeShown { topBar(layout).transition(.move(edge: .top).combined(with: .opacity)) }
            #endif

            if let offered = reader.offer {
                offerBanner(offered)
                    .padding(.horizontal, 14)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            Spacer(minLength: 0)
        }
        #if os(iOS)
        .ignoresSafeArea(edges: .top)
        #endif
        .animation(.smooth(duration: 0.3), value: reader.offer)
    }

    #if os(iOS)
    /// The buttons sit in the row the Dynamic Island is in, either side of it; the title is
    /// one quiet line under it, in a margin the text leaves for it. Nothing covers the page.
    private func topBar(_ layout: TopLayout) -> some View {
        VStack(spacing: 0) {
            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 10) {
                    Button("Back to the Shelf", systemImage: "chevron.down") { dismiss() }
                        .modifier(GlassIcon())
                    Spacer(minLength: 0)
                    Button("Contents", systemImage: "list.bullet") { showingContents = true }
                        .modifier(GlassIcon())
                    Button("Text and Theme", systemImage: "textformat.size") { showingText = true }
                        .modifier(GlassIcon())
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, layout.barTop)

            // A title, not a control: plain text, as a navigation bar draws its title.
            // Glass is for things that can be pressed.
            HStack(spacing: 5) {
                Text(reader.title).fontWeight(.semibold)
                if let chapter = reader.chapterTitle {
                    Text("·")
                    Text(chapter).foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .lineLimit(1)
            .padding(.horizontal, 24)
            .frame(height: TopLayout.titleHeight)
            .padding(.top, layout.titleTop - layout.barTop - TopLayout.barHeight)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
        }
    }
    #else
    @ToolbarContentBuilder
    private var macToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button("Previous Chapter", systemImage: "chevron.left") { reader.chapter(-1) }
                .disabled(!reader.canGoBack)
                .keyboardShortcut("[", modifiers: .command)
            Button("Next Chapter", systemImage: "chevron.right") { reader.chapter(1) }
                .disabled(!reader.canGoForward)
                .keyboardShortcut("]", modifiers: .command)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button("Contents", systemImage: "list.bullet") { showingContents.toggle() }
                .keyboardShortcut("t", modifiers: .command)
                .popover(isPresented: $showingContents, arrowEdge: .bottom) {
                    ContentsList(reader: reader) { showingContents = false }.frame(width: 340, height: 480)
                }
            Button("Text and Theme", systemImage: "textformat.size") { showingText.toggle() }
                .popover(isPresented: $showingText, arrowEdge: .bottom) {
                    TextSettingsPanel().frame(width: 360)
                }
        }
    }
    #endif

    private func offerBanner(_ offered: PositionRecord) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.tint)
            Text("\(offered.deviceName ?? "Another device") is at \(Int((offered.totalProgression * 100).rounded()))%")
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
            Spacer(minLength: 4)
            Button("Stay") { reader.dismissOffer() }.buttonStyle(.plain).foregroundStyle(.secondary)
            Button("Jump There") { reader.acceptOffer() }.buttonStyle(.glassProminent).tint(Color("Ocean")).buttonBorderShape(.capsule).controlSize(.small)
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        .frame(maxWidth: 520)
        .glassEffect(.regular, in: .capsule)
    }

}

/// Where the top controls go, and so where the text begins, from the top safe-area inset.
/// The text always starts below them, shown or not, so showing them never covers a line.
struct TopLayout {
    static let barHeight: CGFloat = 44
    static let titleHeight: CGFloat = 18
    let barTop: CGFloat
    let titleTop: CGFloat
    let textTop: CGFloat

    init(_ inset: CGFloat) {
        #if os(iOS)
        // Centred on the status-bar row, which on an iPhone with a Dynamic Island is the
        // island's row: the buttons go either side of it.
        barTop = max(6, inset / 2 - Self.barHeight / 2)
        titleTop = max(barTop + Self.barHeight, inset) + 2
        textTop = titleTop + Self.titleHeight + 10
        #else
        // A Mac window has its own toolbar; the page only clears the title bar.
        barTop = 0
        titleTop = 0
        textTop = inset + 14
        #endif
    }
}

private struct GlassIcon: ViewModifier {
    func body(content: Content) -> some View {
        content
            .labelStyle(.iconOnly)
            .font(.body.weight(.medium))
            .frame(width: 44, height: 44)
            .contentShape(.circle)
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
    }
}

/// Everything about how a page looks that the web view needs told.
private struct Appearance: Equatable {
    var settings: ReaderSettings
    var palette: ReaderPalette
    var top: CGFloat
    var bottom: CGFloat

    /// The app draws the turn; the page only asks for it.
    private var curl: Bool {
        #if os(iOS)
        settings.pageTurn == .curl
        #else
        false
        #endif
    }

    func apply(to web: ReaderWeb) {
        // A Mac scales text by zooming the page, which scales CSS pixels with it; lengths
        // meant in points are divided back.
        #if os(macOS)
        let zoom = Double(settings.textScale) / 100
        let scale = 100
        #else
        let zoom = 1.0
        let scale = settings.textScale
        #endif

        web.apply([
            "paged": settings.paginated,
            "font": settings.font.css,
            "lineHeight": settings.lineHeight,
            "justify": settings.justify,
            "hyphenate": settings.hyphenate,
            "bold": settings.bold,
            "letterSpacing": settings.letterSpacing ?? NSNull(),
            "wordSpacing": settings.wordSpacing ?? NSNull(),
            "paragraphSpacing": settings.paragraphSpacing ?? NSNull(),
            "paragraphIndent": settings.paragraphIndent ?? NSNull(),
            "curl": curl,
            "scale": scale,
            "bg": palette.background,
            "fg": palette.text,
            "link": palette.link,
            "selection": palette.selection,
            "margin": (Double(settings.margin) / zoom).rounded(),
            "top": (Double(top) / zoom).rounded(),
            "bottom": (Double(max(bottom, 10) + 26) / zoom).rounded(),
        ], zoom: zoom, background: palette.backgroundColor, paged: settings.paginated)
    }
}
