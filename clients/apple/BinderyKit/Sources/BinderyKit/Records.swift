import Foundation

/// A book on the shelf. The first block mirrors the server's record; the second is what this
/// device knows that the server does not.
public struct BookRecord: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var revision: String
    public var title: String
    public var sortTitle: String
    public var authors: [String]
    public var seriesName: String?
    public var seriesIndex: Double?
    public var summary: String?
    public var tags: [String]
    public var chapters: Int?
    public var addedAt: Date
    public var updatedAt: Date
    public var sourceURL: String?
    public var coverHref: String?
    public var fileHref: String?
    public var remoteSHA: String?
    public var remoteSize: Int64

    /// Hash of the EPUB on this device; nil when there is none.
    public var localSHA: String?
    /// Whether this book should be kept on the device and kept current.
    public var wanted: Bool
    /// The file was replaced by a newer one since the book was last opened.
    public var hasNewContent: Bool
    public var lastOpenedAt: Date?
    /// The book revision the stored cover was fetched at.
    public var coverRevision: String?
    public var downloadFailed: Bool

    public init(
        id: String, revision: String = "", title: String, sortTitle: String? = nil, authors: [String] = [],
        seriesName: String? = nil, seriesIndex: Double? = nil, summary: String? = nil, tags: [String] = [],
        chapters: Int? = nil, addedAt: Date = .distantPast, updatedAt: Date = .distantPast, sourceURL: String? = nil,
        coverHref: String? = nil, fileHref: String? = nil, remoteSHA: String? = nil, remoteSize: Int64 = 0,
        localSHA: String? = nil, wanted: Bool = true, hasNewContent: Bool = false, lastOpenedAt: Date? = nil,
        coverRevision: String? = nil, downloadFailed: Bool = false
    ) {
        self.id = id; self.revision = revision; self.title = title; self.sortTitle = sortTitle ?? title
        self.authors = authors; self.seriesName = seriesName; self.seriesIndex = seriesIndex
        self.summary = summary; self.tags = tags; self.chapters = chapters
        self.addedAt = addedAt; self.updatedAt = updatedAt; self.sourceURL = sourceURL
        self.coverHref = coverHref; self.fileHref = fileHref; self.remoteSHA = remoteSHA; self.remoteSize = remoteSize
        self.localSHA = localSHA; self.wanted = wanted; self.hasNewContent = hasNewContent
        self.lastOpenedAt = lastOpenedAt; self.coverRevision = coverRevision; self.downloadFailed = downloadFailed
    }

    public var isDownloaded: Bool { localSHA != nil }
    /// A file is its hash. Nothing else — not dates, not revisions — decides whether to fetch.
    public var needsDownload: Bool { wanted && fileHref != nil && (localSHA == nil || localSHA != remoteSHA) }
    public var authorLine: String { authors.joined(separator: ", ") }
}

/// Where the person is in a book — the contract's Locator, plus sync bookkeeping.
public struct PositionRecord: Codable, Sendable, Hashable {
    public var bookID: String
    public var href: String?
    public var spineIndex: Int
    public var progression: Double
    public var totalProgression: Double
    public var readAt: Date
    /// Changed here and not yet pushed.
    public var dirty: Bool
    /// Set when the position was adopted from another device.
    public var deviceName: String?
    /// A position from a reader that does not speak locators: only the percentage is real.
    public var approximate: Bool

    public init(
        bookID: String, href: String?, spineIndex: Int, progression: Double, totalProgression: Double,
        readAt: Date, dirty: Bool, deviceName: String? = nil, approximate: Bool = false
    ) {
        self.bookID = bookID; self.href = href; self.spineIndex = spineIndex; self.progression = progression
        self.totalProgression = totalProgression; self.readAt = readAt; self.dirty = dirty
        self.deviceName = deviceName; self.approximate = approximate
    }
}

/// The server this device is paired with. The token is not here: it lives in the keychain.
public struct Pairing: Codable, Sendable, Equatable {
    public var serverURL: String
    public var serverName: String
    public var accountName: String?
    public var deviceName: String?
    /// The server refused the token; reading still works, syncing waits for a new pairing.
    public var rejected: Bool = false
}

public struct SyncSettings: Codable, Sendable, Equatable {
    /// Keep every book on the device, rather than only the ones chosen.
    public var downloadAll = true
    /// Leave downloads for Wi-Fi: no cellular, no hotspot, no Low Data Mode.
    public var wifiOnly = false
    public var backgroundRefresh = true
    public var notifyUpdates = true
    /// Show downloads in the Dynamic Island and on the Lock Screen.
    public var liveActivity = true
    /// Battery use, crashes and timings go to the collector the server names, if it names one.
    public var shareDiagnostics = true

    public init() {}

    /// Field by field, as `ReaderSettings` is and for the same reason: a setting an older
    /// version did not save must not cost the person their shelf.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value(_ key: CodingKeys, _ fallback: Bool) -> Bool { (try? c.decodeIfPresent(Bool.self, forKey: key)) ?? fallback }
        let d = SyncSettings()
        downloadAll = value(.downloadAll, d.downloadAll)
        wifiOnly = value(.wifiOnly, d.wifiOnly)
        backgroundRefresh = value(.backgroundRefresh, d.backgroundRefresh)
        notifyUpdates = value(.notifyUpdates, d.notifyUpdates)
        liveActivity = value(.liveActivity, d.liveActivity)
        shareDiagnostics = value(.shareDiagnostics, d.shareDiagnostics)
    }
}

public enum ReaderTheme: String, Codable, Sendable, CaseIterable { case system, light, sepia, dark, black }
/// The faces a reader can choose. All of them ship with iOS and macOS, so none is bundled.
public enum ReaderFont: String, Codable, Sendable, CaseIterable {
    case publisher, serif, sans, rounded
    case athelas, charter, georgia, iowan, palatino, seravek, times
}

/// How a paginated book turns its pages.
public enum PageTurn: String, Codable, Sendable, CaseIterable {
    /// A sheet of paper that follows the finger, as Apple Books turns it. iPhone and iPad.
    case curl
    /// The page slides over the one beneath it.
    case slide
    /// No pages: the chapter is one long scroll.
    case scroll

    /// What a person who has never chosen gets: the curl where there is one.
    public static var standard: PageTurn {
        #if os(iOS)
        .curl
        #else
        .slide
        #endif
    }
}

/// How the reader lays out a book. Every value that can mean "leave it as the book has it"
/// uses `nil` (or 0, for the older line height) for that.
///
/// Decoded field by field: this is saved inside the shelf file, and a field added here must
/// never make an older file unreadable, nor a field this version does not know lose the rest.
public struct ReaderSettings: Codable, Sendable, Equatable {
    public var theme = ReaderTheme.system
    public var font = ReaderFont.publisher
    /// Percent of the book's own size.
    public var textScale = 100
    /// Line height as a multiple; 0 leaves the book's own.
    public var lineHeight = 0.0
    /// Side margin in points.
    public var margin = 24
    public var justify = false
    /// Break long words at the end of a line. Matters most for justified text.
    public var hyphenate = true
    /// Thicken every stroke, as Apple Books' Bold Text does.
    public var bold = false
    /// Extra space between letters, in em; nil leaves the book's.
    public var letterSpacing: Double?
    /// Extra space between words, in em; nil leaves the book's.
    public var wordSpacing: Double?
    /// Space between paragraphs, in em; nil leaves the book's.
    public var paragraphSpacing: Double?
    /// First-line indent, in em; nil leaves the book's.
    public var paragraphIndent: Double?
    /// Ignored (and kept as it was) when `paginated` is false.
    public var pageTurn = PageTurn.standard
    public var keepScreenOn = true
    /// The colour the next highlight is made in: the last one chosen.
    public var highlightColor = HighlightColor.yellow

    /// Kept for what was saved before `pageTurn`: paged or not.
    public var paginated: Bool {
        get { pageTurn != .scroll }
        set {
            if newValue == paginated { return }
            pageTurn = newValue ? PageTurn.standard : .scroll
        }
    }

    /// Whether the spacing, indent and weight are all the book's own.
    public var usesBookLayout: Bool {
        lineHeight == 0 && letterSpacing == nil && wordSpacing == nil && paragraphSpacing == nil
            && paragraphIndent == nil && !bold
    }

    public mutating func resetLayout() {
        lineHeight = 0
        letterSpacing = nil
        wordSpacing = nil
        paragraphSpacing = nil
        paragraphIndent = nil
        bold = false
    }

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case theme, font, textScale, lineHeight, margin, justify, hyphenate, bold
        case letterSpacing, wordSpacing, paragraphSpacing, paragraphIndent
        case pageTurn, paginated, keepScreenOn, highlightColor
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback
        }
        let d = ReaderSettings()
        theme = value(.theme, d.theme)
        font = value(.font, d.font)
        textScale = value(.textScale, d.textScale)
        lineHeight = value(.lineHeight, d.lineHeight)
        margin = value(.margin, d.margin)
        justify = value(.justify, d.justify)
        hyphenate = value(.hyphenate, d.hyphenate)
        bold = value(.bold, d.bold)
        letterSpacing = value(.letterSpacing, d.letterSpacing)
        wordSpacing = value(.wordSpacing, d.wordSpacing)
        paragraphSpacing = value(.paragraphSpacing, d.paragraphSpacing)
        paragraphIndent = value(.paragraphIndent, d.paragraphIndent)
        keepScreenOn = value(.keepScreenOn, d.keepScreenOn)
        highlightColor = value(.highlightColor, d.highlightColor)
        if let turn = try? c.decodeIfPresent(PageTurn.self, forKey: .pageTurn) {
            pageTurn = turn
        } else if value(.paginated, true) == false {
            pageTurn = .scroll
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(theme, forKey: .theme)
        try c.encode(font, forKey: .font)
        try c.encode(textScale, forKey: .textScale)
        try c.encode(lineHeight, forKey: .lineHeight)
        try c.encode(margin, forKey: .margin)
        try c.encode(justify, forKey: .justify)
        try c.encode(hyphenate, forKey: .hyphenate)
        try c.encode(bold, forKey: .bold)
        try c.encodeIfPresent(letterSpacing, forKey: .letterSpacing)
        try c.encodeIfPresent(wordSpacing, forKey: .wordSpacing)
        try c.encodeIfPresent(paragraphSpacing, forKey: .paragraphSpacing)
        try c.encodeIfPresent(paragraphIndent, forKey: .paragraphIndent)
        try c.encode(pageTurn, forKey: .pageTurn)
        // Still written, so an older version of the app reading this file keeps the mode.
        try c.encode(paginated, forKey: .paginated)
        try c.encode(keepScreenOn, forKey: .keepScreenOn)
        try c.encode(highlightColor, forKey: .highlightColor)
    }
}

// ---------------------------------------------------------------------- wire → records

public func parseInstant(_ value: String) -> Date {
    if let date = try? Date(value, strategy: .iso8601) { return date }
    let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    return (try? Date(value, strategy: fractional)) ?? .distantPast
}

public func formatInstant(_ date: Date) -> String {
    date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
}

extension BookDTO {
    /// The server's record laid over what this device already knew about the book.
    public func record(over old: BookRecord?, downloadAll: Bool) -> BookRecord {
        let epub = files?.first { $0.format.lowercased() == "epub" }
        let sha = epub?.sha256?.lowercased()

        return BookRecord(
            id: id, revision: revision, title: title, sortTitle: sortTitle, authors: authors ?? [],
            seriesName: series?.name, seriesIndex: series?.index, summary: summary, tags: tags ?? [],
            chapters: chapters, addedAt: parseInstant(addedAt), updatedAt: parseInstant(updatedAt),
            sourceURL: source?.url, coverHref: cover?.href, fileHref: epub?.href, remoteSHA: sha,
            remoteSize: epub?.sizeBytes ?? 0,
            localSHA: old?.localSHA, wanted: old?.wanted ?? downloadAll, hasNewContent: old?.hasNewContent ?? false,
            lastOpenedAt: old?.lastOpenedAt, coverRevision: old?.coverRevision,
            // A new file is a new chance; an old failure says nothing about it.
            downloadFailed: old?.downloadFailed == true && old?.remoteSHA == sha
        )
    }
}

extension PositionDTO {
    public func record() -> PositionRecord? {
        let at = parseInstant(readAt)
        let from = mine == true ? nil : device.name

        if let locator {
            return PositionRecord(
                bookID: bookId, href: locator.href, spineIndex: locator.spineIndex, progression: locator.progression,
                totalProgression: locator.totalProgression, readAt: at, dirty: false, deviceName: from
            )
        }
        // Another kind of reader: all it can tell us is how far through the book it was.
        if let percentage {
            return PositionRecord(
                bookID: bookId, href: nil, spineIndex: 0, progression: 0, totalProgression: min(1, max(0, percentage)),
                readAt: at, dirty: false, deviceName: from, approximate: true
            )
        }
        return nil
    }
}
