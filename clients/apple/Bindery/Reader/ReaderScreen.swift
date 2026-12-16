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
                    .opacity(reader.chapterShown || reader.paperShown ? 0 : 1)
                    .allowsHitTesting(false)

                chrome
                #if os(iOS)
                titleLine(insets.top, palette)
                #endif

                ReaderFoot(
                    reader: reader, palette: palette, paged: settings.paginated,
                    close: { dismiss() }, contents: { showingContents.toggle() }, text: { showingText.toggle() }
                )
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, max(insets.bottom, 10) - 4)
                    // While text is selected the book scrolls under here, and is all there is.
                    .opacity(reader.unrolled ? 0 : 1)
                    .allowsHitTesting(!reader.unrolled)
                    .animation(.smooth(duration: 0.2), value: reader.unrolled)
                    .ignoresSafeArea(edges: .bottom)

                #if os(iOS)
                // The book stays in full view behind the text settings, to see them take
                // effect, but a touch on it only puts them away.
                if showingText {
                    Color.clear
                        .contentShape(.rect)
                        .ignoresSafeArea()
                        .gesture(DragGesture(minimumDistance: 0).onEnded { _ in showingText = false })
                        .accessibilityLabel("Close Text and Theme")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { showingText = false }
                }
                #endif
            }
            .onChange(of: Appearance(settings: settings, palette: palette, top: insets.top, bottom: insets.bottom), initial: true) { _, appearance in
                appearance.apply(to: reader.web)
                reader.begin()
            }
        }
        .preferredColorScheme(settings.theme == .system ? nil : palette.scheme)
        #if os(iOS)
        .statusBarHidden(!reader.chromeShown)
        .persistentSystemOverlays(reader.chromeShown ? .automatic : .hidden)
        // The scrubber sits just above the home indicator, and a sideways swipe there is
        // the system's app switcher: ask for that swipe twice, so a scrub isn't taken.
        .defersSystemGestures(on: .bottom)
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
        // Made here, or brought by a sync: either way the shelf has it, and the page follows.
        .onChange(of: reader.held) { Task { await reader.placeHighlights() } }
        .sheet(isPresented: Binding(get: { edited != nil }, set: { if !$0 { reader.editing = nil } })) {
            if let edited {
                HighlightEditor(reader: reader, record: edited).id(edited.id)
                    .presentationDetents([.medium, .large])
            }
        }
        .alert(reader.refusal ?? "", isPresented: Binding(get: { reader.refusal != nil }, set: { if !$0 { reader.refusal = nil } })) {
            Button("OK") {}
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { reader.flush() }
            if phase == .background { reader.left() }
            if phase == .active { reader.returned() }
        }
        .onAppear {
            reader.openExternal = { openURL($0) }
            #if os(macOS)
            reader.web.webView.window?.makeFirstResponder(reader.web.webView)
            #endif
        }
    }

    private var edited: HighlightRecord? { reader.editing.flatMap { id in reader.held.first { $0.id == id } } }

    /// The book's pages: paper that curls, or the web view turning its own.
    private func page(_ settings: ReaderSettings, _ palette: ReaderPalette) -> some View {
        #if os(iOS)
        PagesView(curl: reader.curl, paper: palette.backgroundColor, curls: settings.pageTurn == .curl && !reader.unrolled)
        #else
        ReaderWebView(web: reader.web)
        #endif
    }

    // ------------------------------------------------------------------ controls

    #if os(iOS)
    /// The book and chapter, in plain text (not glass: it is not a button) in the gap between
    /// the Dynamic Island and the first line of text, while the controls are shown.
    private func titleLine(_ top: CGFloat, _ palette: ReaderPalette) -> some View {
        VStack {
            if reader.chromeShown {
                HStack(spacing: 4) {
                    Text(reader.title).fontWeight(.semibold).foregroundStyle(palette.textColor.opacity(0.85))
                    if let chapter = reader.chapterTitle { Text("· \(chapter)") }
                }
                .font(.caption)
                .foregroundStyle(palette.textColor.opacity(0.5))
                .lineLimit(1)
                .padding(.horizontal, 40)
                .padding(.top, max(top + 4, 24))
                .accessibilityAddTraits(.isHeader)
                .transition(.opacity)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
        .ignoresSafeArea(edges: .top)
        .allowsHitTesting(false)
        .animation(.smooth(duration: 0.25), value: reader.chromeShown)
    }
    #endif

    /// Only a banner comes down from the top now: the controls live in the foot of the page.
    private var chrome: some View {
        VStack {
            if let offered = reader.offer {
                offerBanner(offered).transition(.move(edge: .top).combined(with: .opacity))
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .animation(.smooth(duration: 0.3), value: reader.offer)
    }

    #if os(macOS)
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
            Button("Highlight", systemImage: "highlighter") { reader.web.takeSelection(withNote: false) }
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .help("Highlight the selected text")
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

struct GlassIcon: ViewModifier {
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

    /// What the foot of the page needs above the safe area. On iOS its buttons stand 40
    /// points into the page when they are shown, and the text should end clear of them.
    private var foot: CGFloat {
        #if os(iOS)
        52
        #else
        26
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
            "top": (Double(top + 36) / zoom).rounded(), // room for the title line under the island
            "bottom": (Double(max(bottom, 10) + foot) / zoom).rounded(),
        ], zoom: zoom, background: palette.backgroundColor, paged: settings.paginated)
    }
}
