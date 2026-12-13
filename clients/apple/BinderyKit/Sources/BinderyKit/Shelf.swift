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
            lastSyncAt: lastSyncAt, syncSettings: syncSettings, readerSettings: readerSettings
        )
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }
}
