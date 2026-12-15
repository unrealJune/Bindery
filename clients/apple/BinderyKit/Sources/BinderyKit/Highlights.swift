import Foundation

/// The colours a highlight can have (docs/CLIENT-API.md §5.1). A colour from a newer server
/// is kept as it came, and drawn as the first of these.
public enum HighlightColor: String, Codable, Sendable, CaseIterable { case yellow, green, blue, pink, purple }

/// A passage the person marked, from any of their devices.
///
/// Not tied to a book record: the server lists highlights for books that have left the
/// shelf, and a book put back has them again.
public struct HighlightRecord: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var bookID: String
    public var text: String
    public var note: String?
    public var color: String
    public var before: String?
    public var after: String?
    public var href: String?
    public var spineIndex: Int
    public var progression: Double
    public var totalProgression: Double
    public var chapter: String?
    public var createdAt: Date
    public var modifiedAt: Date
    /// Deleted here, and kept only until the server has been told.
    public var deleted: Bool
    /// Changed here and not yet sent.
    public var dirty: Bool

    public init(
        id: String = UUID().uuidString.lowercased(), bookID: String, text: String, note: String? = nil, color: String = "yellow",
        before: String? = nil, after: String? = nil, href: String? = nil, spineIndex: Int, progression: Double,
        totalProgression: Double, chapter: String? = nil, createdAt: Date = .now, modifiedAt: Date? = nil,
        deleted: Bool = false, dirty: Bool = true
    ) {
        self.id = id; self.bookID = bookID; self.text = text; self.note = note; self.color = color
        self.before = before; self.after = after; self.href = href; self.spineIndex = spineIndex
        self.progression = progression; self.totalProgression = totalProgression; self.chapter = chapter
        self.createdAt = createdAt; self.modifiedAt = modifiedAt ?? createdAt; self.deleted = deleted; self.dirty = dirty
    }

    public var swatch: HighlightColor { HighlightColor(rawValue: color) ?? .yellow }

    /// The contract's limit on a passage; a longer one is refused rather than cut short.
    public static let longestText = 8191

    var write: HighlightWriteDTO {
        if deleted { return HighlightWriteDTO(id: id, modifiedAt: formatInstant(modifiedAt), deleted: true) }
        return HighlightWriteDTO(
            id: id, modifiedAt: formatInstant(modifiedAt), bookId: bookID, text: text, note: note, color: color,
            before: before, after: after,
            locator: LocatorDTO(href: href, spineIndex: spineIndex, progression: progression, totalProgression: totalProgression),
            chapter: chapter, createdAt: formatInstant(createdAt)
        )
    }
}

extension HighlightDTO {
    public func record() -> HighlightRecord {
        HighlightRecord(
            id: id.lowercased(), bookID: bookId, text: text ?? "", note: note, color: color ?? "yellow", before: before, after: after,
            href: locator.href, spineIndex: locator.spineIndex, progression: locator.progression, totalProgression: locator.totalProgression,
            chapter: chapter, createdAt: parseInstant(createdAt), modifiedAt: parseInstant(modifiedAt), deleted: deleted ?? false, dirty: false
        )
    }
}

/// A highlight, and the chapter of this file it is in; nil when the passage is no longer there.
public struct PlacedHighlight: Sendable, Identifiable, Hashable {
    public var record: HighlightRecord
    public var spineIndex: Int?
    public var id: String { record.id }

    public init(record: HighlightRecord, spineIndex: Int?) {
        self.record = record
        self.spineIndex = spineIndex
    }
}

/// Which chapter each highlight is in, in *this* file (docs/CLIENT-API.md §5.2).
///
/// The file may have changed since a passage was marked, so the chapter its locator names is
/// checked for the words, and the others are searched if they are not there. Where in the
/// chapter is marks.js's business, which looks for the same words on the page.
public enum Passages {
    /// Below this many characters, finding the same words in another chapter means nothing.
    private static let distinct = 20

    /// Text as passages are compared: no white space, and none of the invisible characters
    /// that engines keep or drop as they please.
    public static func squeeze(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars where !scalar.properties.isWhitespace {
            switch scalar.value {
            case 0xAD, 0x200B, 0x200C, 0x200D, 0xFEFF: continue
            default: out.append(scalar)
            }
        }
        return String(out)
    }

    /// The spine index of each highlight by its id. An id that maps to nil is one whose
    /// passage is no longer in the book. Reads chapters, so call it off the main thread.
    public static func place(_ highlights: [HighlightRecord], in epub: Epub) -> [String: Int?] {
        func expected(_ highlight: HighlightRecord) -> Int {
            epub.resolve(PositionRecord(
                bookID: highlight.bookID, href: highlight.href, spineIndex: highlight.spineIndex, progression: highlight.progression,
                totalProgression: highlight.totalProgression, readAt: highlight.createdAt, dirty: false
            )).spineIndex
        }
        return place(highlights, chapters: epub.spine.count, expected: expected, text: epub.squeezed)
    }

    static func place(
        _ highlights: [HighlightRecord], chapters: Int, expected: (HighlightRecord) -> Int, text: (Int) -> String
    ) -> [String: Int?] {
        var placed = [String: Int?]()
        var missing = [(id: String, words: String, from: Int)]()

        for (index, here) in Dictionary(grouping: highlights, by: expected) {
            let chapter = text(index)
            for highlight in here {
                let words = squeeze(highlight.text)
                if contains(chapter, words) {
                    placed[highlight.id] = .some(index)
                } else {
                    placed[highlight.id] = .some(nil)
                    if words.count >= distinct { missing.append((highlight.id, words, index)) }
                }
            }
        }

        // Every chapter is read once however many passages are lost, and the nearest wins.
        guard !missing.isEmpty else { return placed }
        for index in 0..<chapters {
            let chapter = text(index)
            for lost in missing where lost.from != index && contains(chapter, lost.words) {
                if let held = placed[lost.id] ?? nil, abs(held - lost.from) <= abs(index - lost.from) { continue }
                placed[lost.id] = .some(index)
            }
        }
        return placed
    }

    /// Character for character, as the page script compares: no case folding, no canonical equivalence.
    private static func contains(_ chapter: String, _ words: String) -> Bool {
        !words.isEmpty && chapter.range(of: words, options: .literal) != nil
    }
}

extension Epub {
    func squeezed(_ spineIndex: Int) -> String {
        guard spine.indices.contains(spineIndex), let resource = resource(spine[spineIndex].href) else { return "" }
        return Passages.squeeze(ChapterText.plain(resource.data))
    }
}
