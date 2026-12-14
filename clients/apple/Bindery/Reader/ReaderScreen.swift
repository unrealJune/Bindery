import BinderyKit
import SwiftUI

/// The reader for one book: full screen on iPhone and iPad, in the shelf's window on a Mac.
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
                        Button("Back to the Shelf") { model.reading = nil; dismiss() }.buttonStyle(.glassProminent).tint(Color("Ocean"))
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
    @State private var scrub: Double?

    var body: some View {
        let settings = model.shelf.readerSettings
        let palette = ReaderPalette.of(settings.theme, system: systemScheme)

        GeometryReader { proxy in
            let insets = proxy.safeAreaInsets

            ZStack {
                palette.backgroundColor.ignoresSafeArea()

                ReaderWebView(web: reader.web)
                    .ignoresSafeArea()

                // A chapter being laid out is covered, not hidden: a web view that is not
                // on screen does not run the frames its layout waits for.
                palette.backgroundColor
                    .ignoresSafeArea()
                    .opacity(reader.chapterShown ? 0 : 1)
                    .allowsHitTesting(false)

                footer(palette)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, max(insets.bottom, 10) - 4)
                    .ignoresSafeArea()
                    .opacity(reader.chromeShown ? 0 : 1)
                    .allowsHitTesting(false)

                chrome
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

    /// Where you are, quietly, at the foot of the page.
    private func footer(_ palette: ReaderPalette) -> some View {
        HStack(spacing: 6) {
            if model.shelf.readerSettings.paginated, reader.place.pages > 1 {
                Text("\(reader.place.page + 1) of \(reader.place.pages)")
                Text("·")
            }
            Text("\(Int((reader.totalProgression * 100).rounded()))%")
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(palette.textColor.opacity(0.42))
    }

    // ------------------------------------------------------------------ controls

    /// The controls float on glass over the page and leave when the page is tapped.
    @ViewBuilder
    private var chrome: some View {
        VStack(spacing: 10) {
            #if os(iOS)
            if reader.chromeShown { topBar.transition(.move(edge: .top).combined(with: .opacity)) }
            #endif

            if let offered = reader.offer {
                offerBanner(offered).transition(.move(edge: .top).combined(with: .opacity))
            }

            Spacer(minLength: 0)

            if reader.chromeShown { bottomBar.transition(.move(edge: .bottom).combined(with: .opacity)) }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .animation(.smooth(duration: 0.3), value: reader.offer)
    }

    #if os(iOS)
    private var topBar: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 10) {
                Button("Back to the Shelf", systemImage: "chevron.down") { dismiss() }
                    .modifier(GlassIcon())

                VStack(spacing: 1) {
                    Text(reader.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if let chapter = reader.chapterTitle {
                        Text(chapter).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .padding(.horizontal, 18)
                .frame(maxWidth: .infinity, minHeight: 44)
                .glassEffect(.regular, in: .capsule)

                Button("Contents", systemImage: "list.bullet") { showingContents = true }
                    .modifier(GlassIcon())
                Button("Text and Theme", systemImage: "textformat.size") { showingText = true }
                    .modifier(GlassIcon())
            }
        }
    }
    #else
    @ToolbarContentBuilder
    private var macToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button("Back to the Shelf", systemImage: "chevron.backward") { model.reading = nil }
                .keyboardShortcut(.cancelAction)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button("Previous Chapter", systemImage: "backward.end") { reader.chapter(-1) }
                .disabled(!reader.canGoBack)
                .keyboardShortcut("[", modifiers: .command)
            Button("Next Chapter", systemImage: "forward.end") { reader.chapter(1) }
                .disabled(!reader.canGoForward)
                .keyboardShortcut("]", modifiers: .command)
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

    private var bottomBar: some View {
        let total = scrub ?? reader.totalProgression

        return VStack(spacing: 6) {
            HStack {
                Text(scrub.map(reader.chapterTitle(atTotal:)) ?? reader.chapterTitle ?? reader.title)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text("\(Int((total * 100).rounded()))%").monospacedDigit()
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)

            HStack(spacing: 12) {
                Button("Previous Chapter", systemImage: "backward.end.fill") { reader.chapter(-1) }
                    .disabled(!reader.canGoBack)
                Slider(
                    value: Binding(get: { total }, set: { scrub = $0 }), in: 0...1,
                    onEditingChanged: { editing in
                        if !editing, let target = scrub {
                            reader.seek(target)
                            scrub = nil
                        }
                    }
                )
                .accessibilityLabel("Position in the book")
                Button("Next Chapter", systemImage: "forward.end.fill") { reader.chapter(1) }
                    .disabled(!reader.canGoForward)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(maxWidth: 560)
        .glassEffect(.regular, in: .rect(cornerRadius: 28, style: .continuous))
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
            "scale": scale,
            "bg": palette.background,
            "fg": palette.text,
            "link": palette.link,
            "selection": palette.selection,
            "margin": (Double(settings.margin) / zoom).rounded(),
            "top": (Double(top + 14) / zoom).rounded(),
            "bottom": (Double(max(bottom, 10) + 26) / zoom).rounded(),
        ], zoom: zoom, background: palette.backgroundColor, paged: settings.paginated)
    }
}

struct ContentsList: View {
    let reader: ReaderModel
    let done: () -> Void

    var body: some View {
        let entries = reader.epub?.toc ?? []
        let current = reader.epub?.tocIndex(at: reader.place.spineIndex)

        NavigationStack {
            ScrollViewReader { scroll in
                List(entries) { entry in
                    Button {
                        reader.go(entry.spineIndex, 0, anchor: entry.fragment)
                        done()
                    } label: {
                        HStack {
                            Text(entry.title)
                                .fontWeight(entry.id == current ? .semibold : .regular)
                                .foregroundStyle(entry.id == current ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                                .padding(.leading, CGFloat(entry.depth) * 16)
                            Spacer()
                            if entry.id == current { Image(systemName: "bookmark.fill").font(.caption).foregroundStyle(.tint) }
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .id(entry.id)
                }
                .onAppear { if let current { scroll.scrollTo(current, anchor: .center) } }
            }
            .overlay {
                if entries.isEmpty {
                    ContentUnavailableView("No Contents", systemImage: "list.bullet")
                }
            }
            .navigationTitle("Contents")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
    }
}

struct TextSettingsPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var systemScheme

    var body: some View {
        @Bindable var shelf = model.shelf
        let settings = shelf.readerSettings

        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 12) {
                    ForEach(ReaderTheme.allCases, id: \.self) { theme in
                        let palette = ReaderPalette.of(theme, system: systemScheme)
                        Button {
                            shelf.readerSettings.theme = theme
                        } label: {
                            VStack(spacing: 6) {
                                Text("Aa")
                                    .font(.system(.title3, design: .serif, weight: .medium))
                                    .foregroundStyle(palette.textColor)
                                    .frame(maxWidth: .infinity, minHeight: 52)
                                    .background(palette.backgroundColor, in: .rect(cornerRadius: 16, style: .continuous))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                                            .strokeBorder(settings.theme == theme ? AnyShapeStyle(.tint) : AnyShapeStyle(.separator), lineWidth: settings.theme == theme ? 2.5 : 1)
                                    }
                                Text(theme.label).font(.caption2).foregroundStyle(settings.theme == theme ? .primary : .secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(settings.theme == theme ? .isSelected : [])
                    }
                }

                HStack(spacing: 14) {
                    Button("Smaller Text", systemImage: "textformat.size.smaller") { shelf.readerSettings.textScale = max(70, settings.textScale - 10) }
                        .disabled(settings.textScale <= 70)
                    Text("\(settings.textScale)%").font(.subheadline.monospacedDigit().weight(.medium)).frame(minWidth: 52)
                    Button("Larger Text", systemImage: "textformat.size.larger") { shelf.readerSettings.textScale = min(220, settings.textScale + 10) }
                        .disabled(settings.textScale >= 220)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.glass)
                .controlSize(.large)
                .frame(maxWidth: .infinity)

                labeled("Typeface") {
                    Picker("Typeface", selection: $shelf.readerSettings.font) {
                        ForEach(ReaderFont.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                }
                labeled("Line Spacing") {
                    Picker("Line Spacing", selection: $shelf.readerSettings.lineHeight) {
                        Text("Book’s").tag(0.0)
                        Text("Snug").tag(1.35)
                        Text("Open").tag(1.6)
                        Text("Airy").tag(1.9)
                    }
                }
                labeled("Margins") {
                    Slider(value: Binding(get: { Double(settings.margin) }, set: { shelf.readerSettings.margin = Int($0) }), in: 8...72, step: 4) {
                        Text("Side margins")
                    } minimumValueLabel: {
                        Image(systemName: "rectangle.portrait")
                    } maximumValueLabel: {
                        Image(systemName: "rectangle.portrait.inset.filled")
                    }
                }

                VStack(spacing: 12) {
                    Toggle("Turn Pages", isOn: $shelf.readerSettings.paginated)
                    Toggle("Justify Text", isOn: $shelf.readerSettings.justify)
                    #if os(iOS)
                    Toggle("Keep the Screen On", isOn: $shelf.readerSettings.keepScreenOn)
                    #endif
                }
            }
            .padding(22)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func labeled(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content().pickerStyle(.segmented).labelsHidden()
        }
    }
}
