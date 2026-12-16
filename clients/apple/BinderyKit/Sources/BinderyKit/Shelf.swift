import Foundation
import Observation

/// Everything this device remembers: the shelf, where the person is in each book, the
/// pairing, and their settings. Screens read it; the sync engine and the reader write it.
///
/// It is a few hundred small records, kept whole in memory and written to one file. The
/// file is a cache of the server plus a handful of local facts, so there is no schema to
/// migrate: a file this version cannot read is dropped and the next sync refills it.
@MainActor @Observable
public final class Shelf {
    public private(set) var books: [BookRecord] = []
    public private(set) var positions: [String: PositionRecord] = [:]
    /// By id, deletions not yet sent included.
    public private(set) var highlights: [String: HighlightRecord] = [:]
    /// Where the last sync of highlights stopped; nil to ask for all of them.
    public private(set) var highlightCursor: String?
    public private(set) var pairing: Pairing?
    public private(set) var libraryRevision: String?
    public private(set) var lastSyncAt: Date?
    public var syncSettings = SyncSettings() { didSet { if syncSettings != oldValue { changed() } } }
    public var readerSettings = ReaderSettings() { didSet { if readerSettings != oldValue { changed() } } }

    @ObservationIgnored public let files: BookFiles
    @ObservationIgnored private let vault: TokenVault
    @ObservationIgnored private let stateURL: URL
    @ObservationIgnored private var saving: Task<Void, Never>?
    @ObservationIgnored private var loading = true

    private struct Snapshot: Codable {
        var books: [BookRecord] = []
        var positions: [PositionRecord] = []
        var pairing: Pairing?
        var libraryRevision: String?
        var lastSyncAt: Date?
        var syncSettings: SyncSettings?
        var readerSettings: ReaderSettings?
        var highlights: [HighlightRecord]?
        var highlightCursor: String?
    }

    public init(directory: URL, vault: TokenVault) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.files = BookFiles(root: directory)
        self.vault = vault
        self.stateURL = directory.appending(path: "shelf.json")

        if let data = try? Data(contentsOf: stateURL), let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) {
            books = snapshot.books
            positions = Dictionary(snapshot.positions.map { ($0.bookID, $0) }, uniquingKeysWith: { first, _ in first })
            pairing = snapshot.pairing
            libraryRevision = snapshot.libraryRevision
            lastSyncAt = snapshot.lastSyncAt
            syncSettings = snapshot.syncSettings ?? SyncSettings()
            readerSettings = snapshot.readerSettings ?? ReaderSettings()
            highlights = Dictionary((snapshot.highlights ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            highlightCursor = snapshot.highlightCursor
        }
        loading = false
    }

    /// The default place: Application Support, which is backed up and not user-visible.
    public static func standard() -> Shelf {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return Shelf(directory: support.appending(path: "Bindery", directoryHint: .isDirectory), vault: KeychainVault())
    }

    // ------------------------------------------------------------------ pairing

    public var token: String? { vault.read() }

    public func api(session: URLSession = BinderyAPI.defaultSession) -> BinderyAPI? {
        guard let pairing, !pairing.rejected, let token = vault.read() else { return nil }
        return BinderyAPI(server: pairing.serverURL, token: token, session: session)
    }

    public func pair(server: URL, token: String, session: SessionDTO) {
        // The same person pairing with the same server again keeps the highlights they made:
        // what they wrote while the old token was refused is nowhere but here.
        if !isSamePairing(server: server, session: session) { highlights = [:] }
        highlightCursor = nil
        vault.write(token)
        books = []
        positions = [:]
        files.clear()
        libraryRevision = nil
        lastSyncAt = nil
        pairing = Pairing(
            serverURL: server.absoluteString, serverName: session.server.name,
            accountName: session.account?.displayName, deviceName: session.device.name
        )
        changed()
    }

    /// Forget the server: every book, cover and position that came from it.
    public func unpair() {
        vault.clear()
        pairing = nil
        books = []
        positions = [:]
        highlights = [:]
        highlightCursor = nil
        libraryRevision = nil
        lastSyncAt = nil
        files.clear()
        changed()
    }

    public func setRejected(_ rejected: Bool) {
        guard pairing != nil, pairing?.rejected != rejected else { return }
        pairing?.rejected = rejected
        changed()
    }

    // ------------------------------------------------------------------ books

    public func book(_ id: String) -> BookRecord? { books.first { $0.id == id } }

    /// Lays a whole shelf listing over what is held, returning the ids that left it.
    @discardableResult
    public func replaceShelf(with listed: [BookDTO], revision: String) -> [String] {
        let existing = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let downloadAll = syncSettings.downloadAll

        books = listed.map { $0.record(over: existing[$0.id], downloadAll: downloadAll) }
            .sorted { $0.sortTitle.localizedStandardCompare($1.sortTitle) == .orderedAscending }

        let kept = Set(listed.map(\.id))
        let removed = existing.keys.filter { !kept.contains($0) }
        for id in removed {
            positions[id] = nil
            files.remove(id)
        }
        libraryRevision = revision
        changed()
        return removed
    }

    public func update(_ id: String, _ change: (inout BookRecord) -> Void) {
        guard let index = books.firstIndex(where: { $0.id == id }) else { return }
        change(&books[index])
        changed()
    }

    public func setWanted(_ id: String, _ wanted: Bool) {
        update(id) { $0.wanted = wanted; $0.downloadFailed = false }
    }

    public func wantAll() {
        for index in books.indices { books[index].wanted = true; books[index].downloadFailed = false }
        changed()
    }

    public func markOpened(_ id: String, at: Date = .now) {
        update(id) { $0.lastOpenedAt = at; $0.hasNewContent = false }
    }

    public func removeDownload(_ id: String) {
        update(id) { $0.wanted = false; $0.localSHA = nil; $0.hasNewContent = false; $0.downloadFailed = false }
        files.delete(files.epub(id))
        files.delete(files.partial(id))
    }

    public func coverURL(for book: BookRecord) -> URL? {
        guard book.coverRevision != nil else { return nil }
        let url = files.cover(book.id)
        return files.exists(url) ? url : nil
    }

    // ------------------------------------------------------------------ positions

    public func position(_ bookID: String) -> PositionRecord? { positions[bookID] }

    public func setPosition(_ position: PositionRecord) {
        positions[position.bookID] = position
        changed()
    }

    public var dirtyPositions: [PositionRecord] { positions.values.filter(\.dirty) }

    /// Only if nothing was read in the meantime: a push that raced a page turn stays dirty.
    public func markPushed(_ bookID: String, readAt: Date) {
        guard positions[bookID]?.readAt == readAt else { return }
        positions[bookID]?.dirty = false
        changed()
    }

    /// Takes a place handed over by another device (§4.6), if it is for a book held here
    /// and newer than the place already held.
    @discardableResult
    public func adopt(_ handoff: Handoff) -> Bool {
        guard book(handoff.bookID) != nil else { return false }
        if let held = positions[handoff.bookID], held.readAt >= handoff.readAt { return false }
        setPosition(handoff.record)
        return true
    }

    // ------------------------------------------------------------------ highlights

    /// A book's highlights, in no particular order: where they are is the open file's to say.
    public func highlights(in bookID: String) -> [HighlightRecord] {
        highlights.values.filter { $0.bookID == bookID && !$0.deleted }.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    public var dirtyHighlights: [HighlightRecord] { highlights.values.filter(\.dirty).sorted { $0.modifiedAt < $1.modifiedAt } }

    /// How many are nowhere but here, for saying so before they are forgotten.
    public var unsentHighlights: Int { highlights.values.count { $0.dirty && !$0.deleted } }

    /// Whether pairing like this keeps the highlights here: the same person, the same server.
    public func isSamePairing(server: URL, session: SessionDTO) -> Bool {
        pairing?.serverURL == server.absoluteString && pairing?.accountName == session.account?.displayName
    }

    public func add(_ highlight: HighlightRecord) {
        highlights[highlight.id] = highlight
        changed()
    }

    /// Changes a highlight's colour and note. Saying again what it already says is not a change.
    public func changeHighlight(_ id: String, color: String, note: String, at: Date = .now) {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let written = trimmed.isEmpty ? nil : trimmed
        guard var held = highlights[id], !held.deleted, held.color != color || held.note != written else { return }
        held.color = color
        held.note = written
        touch(&held, at)
    }

    /// Kept as a deletion until the server has been told.
    public func deleteHighlight(_ id: String, at: Date = .now) {
        guard var held = highlights[id], !held.deleted else { return }
        held.deleted = true
        touch(&held, at)
    }

    private func touch(_ highlight: inout HighlightRecord, _ at: Date) {
        // Just after the last change, when that came from a device whose clock is ahead.
        highlight.modifiedAt = max(at, highlight.modifiedAt.addingTimeInterval(0.001))
        highlight.dirty = true
        add(highlight)
    }

    /// What the server answered about a change sent to it. One changed again in the
    /// meantime is left as it is: that change is still to be sent.
    func settle(_ sent: HighlightRecord, _ result: HighlightResultDTO) {
        guard highlights[sent.id]?.modifiedAt == sent.modifiedAt else { return }
        if result.status == "superseded", let theirs = result.highlight?.record() {
            highlights[sent.id] = theirs.deleted ? nil : theirs
        } else if sent.deleted {
            highlights[sent.id] = nil
        } else if result.status == "not_found" {
            // Its book is not on the shelf, which may change; until then this is the only
            // copy (CLIENT-API.md §5.4).
            return
        } else {
            // Stored, or refused as it is: either way there is nothing left to send.
            highlights[sent.id]?.dirty = false
        }
        changed()
    }

    /// Changes made elsewhere. One changed here and not yet sent is never overwritten.
    func receive(_ changes: [HighlightRecord], cursor: String) {
        for remote in changes where highlights[remote.id]?.dirty != true {
            highlights[remote.id] = remote.deleted ? nil : remote
        }
        highlightCursor = cursor
        changed()
    }

    public func setLastSync(_ at: Date) {
        lastSyncAt = at
        changed()
    }

    public func forgetRevision() {
        libraryRevision = nil
        changed()
    }

    // ------------------------------------------------------------------ persistence

    private func changed() {
        guard !loading, saving == nil else { return }
        // Page turns and sync progress come in bursts; one write after the burst is plenty.
        saving = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            self?.flush()
        }
    }

    /// Write now. Called when the app is about to stop being able to.
    public func flush() {
        saving?.cancel()
        saving = nil
        let snapshot = Snapshot(
            books: books, positions: Array(positions.values), pairing: pairing, libraryRevision: libraryRevision,
            lastSyncAt: lastSyncAt, syncSettings: syncSettings, readerSettings: readerSettings,
            highlights: Array(highlights.values), highlightCursor: highlightCursor
        )
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }
}
