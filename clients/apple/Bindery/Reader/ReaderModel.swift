import BinderyKit
import SwiftUI

/// Where the reader is right now. Pages are this screen's; the rest is the book's.
struct Place: Equatable {
    var spineIndex = 0
    var progression = 0.0
    var page = 0
    var pages = 1
}

/// Where the reader was before a jump — the scrubber, the contents, a link, a search —
/// so the back button can take them there again.
struct ReturnPoint: Equatable {
    var spineIndex: Int
    var progression: Double
    var total: Double
}

/// One open book: its file, where the reader is in it, and when to save that.
@Observable
final class ReaderModel {
    enum Phase: Equatable { case loading, failed(String), ready }

    private(set) var phase = Phase.loading
    private(set) var title = ""
    private(set) var epub: Epub?
    private(set) var place = Place()
    /// A later position from another of the person's devices, offered rather than imposed.
    private(set) var offer: PositionRecord?
    /// False while a chapter is being laid out, so it never flashes its first page.
    private(set) var chapterShown = false
    /// The curl's paper lies over the page, showing the chapter that is opening under it.
    var paperShown = false
    /// Text is being selected, and the pages are a scroll until that is done.
    private(set) var unrolled = false
    var chromeShown = false
    /// Set by a jump; the back button at the foot of the page returns here.
    private(set) var returnPoint: ReturnPoint?

    // Search, in the contents sheet.
    var searchQuery = "" { didSet { if searchQuery != oldValue { searchSoon() } } }
    private(set) var searchHits: [SearchHit] = []
    private(set) var searching = false

    /// This book's highlights, in reading order.
    private(set) var highlights: [PlacedHighlight] = []
    /// The highlight whose colour and note are open, by id.
    var editing: String?
    /// Said once, then cleared: why a highlight was not made.
    var refusal: String?
    /// The chapter each highlight was found in, by its id, so each is looked for once.
    @ObservationIgnored private var places: [String: Int?] = [:]

    let web = ReaderWeb()
    let bookID: String
    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private var moved = false
    @ObservationIgnored private var begun = false
    @ObservationIgnored private var unsaved: PositionRecord?
    @ObservationIgnored private var saving: Task<Void, Never>?
    @ObservationIgnored var openExternal: (URL) -> Void = { _ in }
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    /// A search hit in a chapter that is still opening: found once it is laid out.
    @ObservationIgnored private var pendingFind: (query: String, hit: SearchHit)?
    /// Page turns since the last jump; after a few, the reader has stayed, and the way back goes.
    @ObservationIgnored private var turnsSinceJump = 0
    #if os(iOS)
    /// The screen stays on while pages turn, not for as long as the book is open.
    @ObservationIgnored let awake = StayAwake { UIApplication.shared.isIdleTimerDisabled = $0 }
    /// The reading going on now, for the diagnostics: how long, and what it took from the battery.
    @ObservationIgnored private var stretch: ReadingStretch?
    /// The paper the pages curl on, made when the curl is first wanted.
    @ObservationIgnored private var curlView: PageCurl?
    var curl: PageCurl {
        if let curlView { return curlView }
        let made = PageCurl(web: web, reader: self)
        curlView = made
        return made
    }
    #endif

    init(bookID: String, app: AppModel) {
        self.bookID = bookID
        self.app = app

        web.events.progress = { [weak self] in self?.onProgress($0, $1, $2, $3, $4) }
        web.events.edge = { [weak self] in self?.onEdge($0) }
        web.events.tap = { [weak self] in
            self?.stillHere()
            withAnimation(.smooth(duration: 0.25)) { self?.chromeShown.toggle() }
        }
        web.events.internalLink = { [weak self] in self?.jump($0, 0, anchor: $1) }
        web.events.externalLink = { [weak self] in self?.openExternal($0) }
        web.events.ready = { [weak self] in self?.onReady() }
        web.events.unrolled = { [weak self] in
            self?.stillHere()
            self?.unrolled = $0
        }
        web.events.lost = { [weak self] in self?.reopen() }
        web.events.highlight = { [weak self] in self?.editing = $0 }
        web.events.selection = { [weak self] in self?.highlight($0, $1, withNote: $2) }
        web.events.turn = { [weak self] direction in
            #if os(iOS)
            self?.curlView?.turn(direction)
            #endif
        }
    }

    func open() async {
        let file = app.shelf.files.epub(bookID)
        guard let book = app.shelf.book(bookID), app.shelf.files.exists(file) else {
            phase = .failed("This book isn't on the device yet.")
            return
        }

        let opened: Epub
        do {
            opened = try await Task.detached { try Epub.open(file) }.value
        } catch {
            phase = .failed(error.localizedDescription)
            return
        }

        epub = opened
        web.epub = opened
        title = book.title
        app.shelf.markOpened(bookID)

        let start = app.shelf.position(bookID).map(opened.resolve) ?? (0, 0)
        place = Place(spineIndex: start.0, progression: start.1)
        phase = .ready
        beginStretch()

        await placeHighlights()

        // Asked after the book is on screen: reading never waits for the network.
        offer = await app.sync.newerElsewhere(bookID)
        await app.sync.refreshHighlights()
    }

    /// Shows the first chapter. Called once the screen has told the web view how a page
    /// should look, so the chapter is laid out right the first time.
    func begin() {
        guard !begun, phase == .ready else { return }
        begun = true
        web.load(place.spineIndex, progression: place.progression)
    }

    /// Opens the chapter again where the reader is: the web engine lost it. In the
    /// background that waits for `returned`, since it would only be lost again.
    private func reopen() {
        guard begun, phase == .ready else { return }
        chapterShown = false
        guard !away else { return }
        web.load(place.spineIndex, progression: place.progression)
    }

    @ObservationIgnored private var away = false

    /// The app is in front again, perhaps hours later. The page must be there and hear
    /// touches: without it there is no way to the controls or out of the book.
    func returned() {
        stillHere()
        guard away else { return }
        away = false
        guard begun, phase == .ready else { return }
        beginStretch()
        Task {
            if await !web.answers(), !away { reopen() }
        }
    }

    func left() {
        away = true
        endStretch()
    }

    /// Someone is reading: the screen stays on a while longer.
    private func stillHere(turned: Bool = false) {
        #if os(iOS)
        awake.touched()
        stretch?.touch(turned: turned)
        #endif
    }

    private func beginStretch() {
        #if os(iOS)
        guard stretch == nil, app.diagnostics.enabled else { return }
        UIDevice.current.isBatteryMonitoringEnabled = true
        stretch = ReadingStretch(power: Self.power)
        #endif
    }

    private func endStretch() {
        #if os(iOS)
        guard let stretch else { return }
        self.stretch = nil
        let settings = app.shelf.readerSettings
        let event = stretch.ended(power: Self.power, [
            "page_turn": .string(settings.pageTurn.rawValue),
            "theme": .string(settings.theme.rawValue),
            "keep_screen_on": .bool(settings.keepScreenOn),
            // The app's scene, not the page's: a book being closed has left the screen already.
            "brightness": UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
                .flatMap { .rounded($0.screen.brightness) },
            "low_power": .bool(ProcessInfo.processInfo.isLowPowerModeEnabled),
        ])
        UIDevice.current.isBatteryMonitoringEnabled = false
        app.diagnostics.record([event].compactMap(\.self))
        #endif
    }

    #if os(iOS)
    private static var power: ReadingStretch.Power? {
        let device = UIDevice.current
        guard device.batteryLevel >= 0 else { return nil }
        return .init(percent: Int((device.batteryLevel * 100).rounded()), charging: device.batteryState != .unplugged)
    }
    #endif

    // ------------------------------------------------------------------ where

    var totalProgression: Double {
        epub?.totalProgression(spineIndex: place.spineIndex, progression: place.progression) ?? 0
    }

    var chapterTitle: String? { epub?.chapterTitle(at: place.spineIndex) }

    func chapterTitle(atTotal total: Double) -> String {
        guard let epub else { return "" }
        let index = epub.locate(total).spineIndex
        return epub.chapterTitle(at: index) ?? "Section \(index + 1) of \(epub.spine.count)"
    }

    var canGoBack: Bool { place.spineIndex > 0 }
    var canGoForward: Bool { place.spineIndex < (epub?.spine.count ?? 1) - 1 }

    private func onReady() {
        withAnimation(.easeOut(duration: 0.18)) { chapterShown = true }
        if let (query, hit) = pendingFind, hit.spineIndex == web.spineIndex {
            pendingFind = nil
            web.find(query, occurrence: hit.occurrence, fallback: hit.progression)
        }
        #if os(iOS)
        curlView?.placeChanged()
        #endif
    }

    private func onProgress(_ spineIndex: Int, _ progression: Double, _ page: Int, _ pages: Int, _ byReader: Bool) {
        let turned = byReader && !moved && page != place.page
        place = Place(spineIndex: spineIndex, progression: progression, page: page, pages: pages)
        #if os(iOS)
        // A report nobody's reading caused is the chapter laid out again (an image arrived,
        // say), perhaps in as many pages as before but not the same ones.
        if byReader { curlView?.placeChanged() } else { curlView?.pagesChanged() }
        #endif
        if turned, returnPoint != nil {
            turnsSinceJump += 1
            if turnsSinceJump >= 3 { withAnimation(.smooth) { returnPoint = nil } }
        }

        // A report that only says "the chapter finished laying out" is not reading, and
        // must not stamp the position as newer than the one another device holds.
        if byReader || moved {
            stillHere(turned: turned || moved)
            moved = false
            remember(spineIndex, progression)
        }
    }

    private func onEdge(_ direction: Int) {
        #if os(iOS)
        // With the curl, even the last page of a chapter turns as paper.
        if let curlView, app.shelf.readerSettings.pageTurn == .curl {
            curlView.turn(direction)
            return
        }
        #endif
        chapter(direction, landing: direction < 0 ? 1 : 0)
    }

    /// To the next or previous chapter; from a page turn, arriving at the near end of it.
    func chapter(_ direction: Int, landing: Double = 0) {
        guard let epub else { return }
        let next = place.spineIndex + direction
        guard epub.spine.indices.contains(next) else { return }
        go(next, landing, anchor: nil)
    }

    func go(_ spineIndex: Int, _ progression: Double, anchor: String?) {
        moved = true
        // A chapter still opening can't be moved within: open it again at the new place.
        if spineIndex == web.spineIndex, chapterShown {
            if let anchor { web.anchor(anchor) } else { web.goTo(progression) }
            return
        }
        chapterShown = false
        place = Place(spineIndex: spineIndex, progression: progression)
        web.load(spineIndex, progression: progression, anchor: anchor)
    }

    /// A jump somewhere else in the book, which the back button can undo.
    func jump(_ spineIndex: Int, _ progression: Double, anchor: String?) {
        markReturn()
        go(spineIndex, progression, anchor: anchor)
    }

    /// Remembers here as the place to come back to, unless a jump is already remembered:
    /// the way back is to where the reader was reading, not to the last stop of a search.
    private func markReturn() {
        turnsSinceJump = 0
        guard returnPoint == nil else { return }
        withAnimation(.smooth) {
            returnPoint = ReturnPoint(spineIndex: place.spineIndex, progression: place.progression, total: totalProgression)
        }
    }

    func goBack() {
        guard let point = returnPoint else { return }
        withAnimation(.smooth) { returnPoint = nil }
        go(point.spineIndex, point.progression, anchor: nil)
    }

    /// To a fraction of the whole book — the scrubber.
    func seek(_ total: Double) {
        guard let (index, progression) = epub?.locate(total) else { return }
        jump(index, progression, anchor: nil)
    }

    // ------------------------------------------------------------------ scrubbing, live

    @ObservationIgnored private var scrubbingFrom: ReturnPoint?
    @ObservationIgnored private var previewing: Task<Void, Never>?
    /// The book has followed the finger somewhere since it took hold.
    @ObservationIgnored private var previewed = false
    var scrubbing: Bool { scrubbingFrom != nil }

    /// The scrubber is held: the book will follow the finger from here.
    func beginScrub() {
        scrubbingFrom = ReturnPoint(spineIndex: place.spineIndex, progression: place.progression, total: totalProgression)
        previewed = false
    }

    /// Shows the page at `total` while the finger is still down. Within the chapter on
    /// screen that is instant; another chapter opens once the finger pauses on it, so
    /// sweeping across the book doesn't open every chapter on the way.
    func preview(_ total: Double) {
        guard scrubbingFrom != nil, let (index, progression) = epub?.locate(total) else { return }
        previewing?.cancel()
        previewing = nil
        if index == web.spineIndex, chapterShown {
            previewed = true
            go(index, progression, anchor: nil)
            return
        }
        previewing = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, !Task.isCancelled else { return }
            previewed = true
            go(index, progression, anchor: nil)
        }
    }

    /// The finger lifted (or the system took the touch) at `total`, or nil to put the book
    /// back where it was.
    func endScrub(at total: Double?) {
        previewing?.cancel()
        previewing = nil
        guard let from = scrubbingFrom else { return }
        scrubbingFrom = nil
        guard let total, abs(total - from.total) > 0.0005, let (index, progression) = epub?.locate(total) else {
            // Back to where it was: no jump happened.
            if previewed { go(from.spineIndex, from.progression, anchor: nil) }
            #if os(iOS)
            curlView?.placeChanged()
            #endif
            return
        }
        // The way back is to where the scrub began, not where the preview last was.
        turnsSinceJump = 0
        if returnPoint == nil { withAnimation(.smooth) { returnPoint = from } }
        // Already opening right there: let it.
        if index == web.spineIndex, !chapterShown, place.progression == progression { return }
        go(index, progression, anchor: nil)
    }

    func acceptOffer() {
        guard let offered = offer, let epub else { return }
        offer = nil
        let (index, progression) = epub.resolve(offered)
        jump(index, progression, anchor: nil)
    }

    // ------------------------------------------------------------------ highlights

    /// What the shelf holds for this book; a change to it is drawn by `placeHighlights`.
    var held: [HighlightRecord] { app.shelf.highlights(in: bookID) }

    /// Finds the chapter of each highlight that is new here, and draws them all.
    func placeHighlights() async {
        guard let epub else { return }
        let unplaced = held.filter { places[$0.id] == nil }
        if !unplaced.isEmpty {
            let found = await Task.detached(priority: .userInitiated) { Passages.place(unplaced, in: epub) }.value
            places.merge(found) { _, new in new }
        }
        // Read again: more may have changed while the chapters were searched. One that came
        // meanwhile is placed by the change that brought it.
        highlights = held.compactMap { record in places[record.id].map { PlacedHighlight(record: record, spineIndex: $0) } }
            .sorted { ($0.spineIndex ?? $0.record.spineIndex, $0.record.progression) < ($1.spineIndex ?? $1.record.spineIndex, $1.record.progression) }
        let redrawn = web.setMarks(highlights)
        #if os(iOS)
        if redrawn { curlView?.pagesChanged() }
        #else
        _ = redrawn
        #endif
    }

    private func highlight(_ spineIndex: Int, _ selection: ReaderWeb.Selection, withNote: Bool) {
        guard let epub, epub.spine.indices.contains(spineIndex) else { return }
        // The contract's limit; cutting a passage short would quietly lose its end.
        guard selection.text.utf16.count <= HighlightRecord.longestText else {
            refusal = "That's too much to highlight at once."
            return
        }
        let record = HighlightRecord(
            bookID: bookID, text: selection.text, color: app.shelf.readerSettings.highlightColor.rawValue,
            before: selection.before, after: selection.after, href: epub.spine[spineIndex].href, spineIndex: spineIndex,
            progression: selection.progression, totalProgression: epub.totalProgression(spineIndex: spineIndex, progression: selection.progression),
            chapter: epub.chapterTitle(at: spineIndex).map { String($0.prefix(300)) }
        )
        places[record.id] = .some(spineIndex)
        app.shelf.add(record)
        sendSoon()
        if withNote { editing = record.id }
    }

    func chooseColor(_ color: HighlightColor) { app.shelf.readerSettings.highlightColor = color }
    func changeHighlight(_ id: String, color: String, note: String) {
        app.shelf.changeHighlight(id, color: color, note: note)
        sendSoon()
    }

    func deleteHighlight(_ id: String) {
        if editing == id { editing = nil }
        app.shelf.deleteHighlight(id)
        sendSoon()
    }

    /// What was just marked or written goes to the server now, not when the book is closed.
    private func sendSoon() {
        sending?.cancel()
        let sync = app.sync
        sending = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            // Its own task: the next change cancels the wait, never a request on its way.
            Task { await sync.pushReading() }
        }
    }

    @ObservationIgnored private var sending: Task<Void, Never>?

    /// To a highlight's page, as a jump the back button can undo.
    func show(_ highlight: PlacedHighlight) {
        guard let index = highlight.spineIndex else { return }
        markReturn()
        moved = true
        if index == web.spineIndex, chapterShown {
            web.mark(highlight.id, fallback: highlight.record.progression)
            return
        }
        chapterShown = false
        place = Place(spineIndex: index, progression: highlight.record.progression)
        web.load(index, progression: highlight.record.progression, mark: highlight.id)
    }

    // ------------------------------------------------------------------ search

    private func searchSoon() {
        searchTask?.cancel()
        let query = searchQuery
        guard let epub, query.trimmingCharacters(in: .whitespaces).count >= 2 else {
            searchHits = []
            searching = false
            return
        }
        searching = true
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let hits = await Task.detached(priority: .userInitiated) { epub.search(query) }.value
            guard !Task.isCancelled, let self else { return }
            searchHits = hits
            searching = false
        }
    }

    /// To a search hit, selected on its page.
    func show(_ hit: SearchHit) {
        markReturn()
        moved = true
        if hit.spineIndex == web.spineIndex, chapterShown {
            web.find(searchQuery, occurrence: hit.occurrence, fallback: hit.progression)
        } else {
            pendingFind = (searchQuery, hit)
            go(hit.spineIndex, hit.progression, anchor: nil)
        }
    }

    func dismissOffer() { offer = nil }

    // ------------------------------------------------------------------ saving

    private func remember(_ spineIndex: Int, _ progression: Double) {
        guard let epub, epub.spine.indices.contains(spineIndex) else { return }
        unsaved = PositionRecord(
            bookID: bookID, href: epub.spine[spineIndex].href, spineIndex: spineIndex, progression: progression,
            totalProgression: epub.totalProgression(spineIndex: spineIndex, progression: progression), readAt: .now, dirty: true
        )

        // Page turns come in bursts; one write after the burst is plenty.
        saving?.cancel()
        saving = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            self?.write()
        }
    }

    private func write() {
        guard let position = unsaved else { return }
        unsaved = nil
        app.shelf.setPosition(position)
    }

    /// The reader is pausing — the app is leaving the screen. Save now and send it on its way.
    func flush() {
        saving?.cancel()
        write()
        app.shelf.flush()
        let sync = app.sync
        Task { await sync.pushReading() }
    }

    func close() {
        endStretch()
        searchTask?.cancel()
        flush()
        #if os(iOS)
        curlView?.close()
        #endif
        web.close()
    }
}
