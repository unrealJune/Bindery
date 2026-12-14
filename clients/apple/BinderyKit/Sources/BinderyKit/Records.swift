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

    public init() {}
}

public enum ReaderTheme: String, Codable, Sendable, CaseIterable { case system, light, sepia, dark, black }
public enum ReaderFont: String, Codable, Sendable, CaseIterable { case publisher, serif, sans, rounded }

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
    public var paginated = true
    public var keepScreenOn = true

    public init() {}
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
