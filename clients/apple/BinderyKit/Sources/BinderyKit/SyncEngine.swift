import Foundation
import Observation
import Synchronization

public struct SyncOutcome: Sendable, Equatable {
    /// Books whose file was replaced by a newer one — "has new chapters".
    public var updated: [String] = []
    /// Books downloaded for the first time.
    public var added: [String] = []
    public var failed = false

    public init(updated: [String] = [], added: [String] = [], failed: Bool = false) {
        self.updated = updated
        self.added = added
        self.failed = failed
    }
}

/// The files a sync is fetching, for anything that wants to show it: a row on the shelf,
/// the Dynamic Island.
public struct DownloadBatch: Sendable, Equatable {
    public var total: Int
    public var done: Int
    /// The book arriving now.
    public var title: String
    /// 0–1 through that book.
    public var fraction: Double
}

/// Keeps the device's copy of the shelf current: the loop of docs/CLIENT-API.md §6.
///
/// One sync runs at a time, whoever asked — a background refresh, the app coming to the
/// front, or a pull on the library. Nothing here is needed to read: a book already on the
/// device opens whether or not any of this ever succeeds.
@MainActor @Observable
public final class SyncEngine {
    public private(set) var running = false
    /// For a person, not a log: why the last sync did not finish.
    public private(set) var error: String?
    /// Fraction done for each book downloading right now.
    public private(set) var downloads: [String: Double] = [:]
    public private(set) var batch: DownloadBatch?

    @ObservationIgnored private let shelf: Shelf
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private let gate = Gate()
    /// Whether the network right now is one a person pays for by the byte.
    @ObservationIgnored public var isMetered: @MainActor () -> Bool = { false }

    public init(shelf: Shelf, session: URLSession = BinderyAPI.defaultSession) {
        self.shelf = shelf
        self.session = session
    }

    /// - Parameter onlyBook: download just this book, and do it on any network: the person asked.
    @discardableResult
    public func sync(onlyBook: String? = nil) async -> SyncOutcome {
        await gate.enter()
        defer { gate.leave() }

        guard let pairing = shelf.pairing else { return SyncOutcome() }
        guard let api = shelf.api(session: session) else { return SyncOutcome(failed: true) }

        running = true
        error = nil
        defer {
            running = false
            downloads = [:]
            batch = nil
        }

        do {
            try await refreshShelf(api)
            try await syncPositions(api)
            try await syncHighlights(api)
            try await fetchCovers(api)
            let outcome = try await fetchFiles(api, onlyBook: onlyBook)
            shelf.setLastSync(.now)
            return outcome
        } catch is CancellationError {
            return SyncOutcome(failed: true)
        } catch APIError.unauthorized {
            shelf.setRejected(true)
            error = "This device is no longer paired. Pair it again to keep syncing."
        } catch let failure as URLError where failure.code == .cancelled {
            return SyncOutcome(failed: true)
        } catch is URLError {
            error = "Couldn't reach \(pairing.serverName). Your downloaded books still open."
        } catch APIError.status(let status) {
            error = "\(pairing.serverName) answered with an error (\(status))."
        } catch {
            // A response this version cannot read. Say so rather than loop on it.
            self.error = "The server sent something this version of the app does not understand."
        }
        return SyncOutcome(failed: true)
    }

    /// Pushes reading positions and highlights without touching the shelf; cheap enough for every pause.
    public func pushReading() async {
        await quietly { try await self.push($0) }
        // On their own: a position the server will not take must not hold back what someone wrote.
        await quietly { try await self.sendHighlights($0) }
    }

    /// Highlights only, both ways: asked when a book opens, so it shows what was marked elsewhere.
    public func refreshHighlights() async {
        await quietly { try await self.syncHighlights($0) }
    }

    private func quietly(_ work: (BinderyAPI) async throws -> Void) async {
        await gate.enter()
        defer { gate.leave() }
        guard let api = shelf.api(session: session) else { return }
        do {
            try await work(api)
        } catch APIError.unauthorized {
            shelf.setRejected(true)
        } catch {
            // Stays dirty; the next sync carries it.
        }
    }

    /// The newest position another device has for a book, if it is ahead of this one.
    /// Asked when a book opens, so "continue on the iPad" works without waiting for a sync.
    public func newerElsewhere(_ bookID: String) async -> PositionRecord? {
        guard let api = shelf.api(session: session),
              let remote = try? await api.position(bookID: bookID), remote.mine != true,
              let record = remote.record() else { return nil }
        if let local = shelf.position(bookID), local.readAt >= record.readAt { return nil }
        return record
    }

    public func clearError() { error = nil }

    // ------------------------------------------------------------------ shelf

    private func refreshShelf(_ api: BinderyAPI) async throws {
        guard case .changed = try await api.library(knownRevision: shelf.libraryRevision) else { return }
        let (revision, listed) = try await walk(api)
        shelf.replaceShelf(with: listed, revision: revision)
    }

    /// Every page under one revision. A revision that changes mid-walk means a page may have
    /// shifted under us — and a book missed that way would be deleted as "no longer listed" —
    /// so the walk starts over rather than trusting what it has.
    private func walk(_ api: BinderyAPI) async throws -> (String, [BookDTO]) {
        attempt: for _ in 0..<4 {
            let first = try await api.books(page: 0)
            var books = first.items
            for page in 1..<max(1, first.pageCount) {
                let next = try await api.books(page: page)
                if next.revision != first.revision { continue attempt }
                books += next.items
            }
            return (first.revision, books)
        }
        throw APIError.shelfKeptChanging
    }

    // ------------------------------------------------------------------ positions

    private func syncPositions(_ api: BinderyAPI) async throws {
        try await push(api)

        for remote in try await api.positions() {
            guard shelf.book(remote.bookId) != nil, let record = remote.record() else { continue }
            // A position read here and not yet pushed is never overwritten; the push above
            // has already had its chance, and the server keeps whichever is newer.
            if let local = shelf.position(remote.bookId), local.dirty || local.readAt >= record.readAt { continue }
            shelf.setPosition(record)
        }
    }

    private func push(_ api: BinderyAPI) async throws {
        for position in shelf.dirtyPositions where !position.approximate {
            let locator = LocatorDTO(
                href: position.href, spineIndex: position.spineIndex,
                progression: position.progression, totalProgression: position.totalProgression
            )
            try await api.putPosition(bookID: position.bookID, PositionWriteDTO(locator: locator, readAt: formatInstant(position.readAt)))
            shelf.markPushed(position.bookID, readAt: position.readAt)
        }
    }

    // ------------------------------------------------------------------ highlights

    private func syncHighlights(_ api: BinderyAPI) async throws {
        do {
            try await sendHighlights(api)
            var more = true
            while more {
                let page = try await api.highlights(since: shelf.highlightCursor)
                shelf.receive((page.items ?? []).map { $0.record() }, cursor: page.cursor)
                more = page.more ?? false
            }
        } catch APIError.status(404) {
            // A server older than highlights. They wait here until it is not.
        }
    }

    /// Sends what is waiting. A server from before highlights has no such address; nor, it
    /// seems from here, does one behind a proxy that lets only reading through. The second is
    /// worth saying: everything else works, and the highlights would wait for ever unseen.
    private func sendHighlights(_ api: BinderyAPI) async throws {
        do {
            try await pushHighlights(api)
        } catch let refusal as APIError where refusal == .status(404) || refusal == .status(405) {
            _ = try await api.highlights(since: shelf.highlightCursor)
            error = "\(shelf.pairing?.serverName ?? "The server") can't be sent highlights at this address. They are kept on this device."
        }
    }

    private func pushHighlights(_ api: BinderyAPI) async throws {
        let dirty = shelf.dirtyHighlights
        for start in stride(from: 0, to: dirty.count, by: 100) {
            let batch = dirty[start..<min(start + 100, dirty.count)]
            let sent = Dictionary(batch.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for result in try await api.sendHighlights(batch.map(\.write)) {
                if let record = sent[result.id.lowercased()] { shelf.settle(record, result) }
            }
        }
    }

    // ------------------------------------------------------------------ files

    private func fetchCovers(_ api: BinderyAPI) async throws {
        let files = shelf.files
        for book in shelf.books {
            guard let href = book.coverHref else {
                if book.coverRevision != nil {
                    files.delete(files.cover(book.id))
                    shelf.update(book.id) { $0.coverRevision = nil }
                }
                continue
            }
            if book.coverRevision == book.revision, files.exists(files.cover(book.id)) { continue }

            do {
                let partial = files.coverPartial(book.id)
                _ = try await api.download(href, to: partial)
                try files.move(partial, into: files.cover(book.id))
                shelf.update(book.id) { $0.coverRevision = book.revision }
            } catch APIError.unauthorized {
                throw APIError.unauthorized
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A cover is decoration. The next sync tries again.
            }
        }
    }

    private func fetchFiles(_ api: BinderyAPI, onlyBook: String?) async throws -> SyncOutcome {
        let pending = shelf.books.filter { $0.needsDownload && (onlyBook == nil || $0.id == onlyBook) }
        guard !pending.isEmpty else { return SyncOutcome() }

        // Someone tapping "download" has decided about their data plan already.
        if onlyBook == nil, shelf.syncSettings.wifiOnly, isMetered() { return SyncOutcome() }

        var outcome = SyncOutcome()
        let files = shelf.files

        for (index, book) in pending.enumerated() {
            guard let href = book.fileHref else { continue }
            downloads[book.id] = 0
            batch = DownloadBatch(total: pending.count, done: index, title: book.title, fraction: 0)
            defer { downloads[book.id] = nil }

            do {
                let partial = files.partial(book.id)
                let size = book.remoteSize
                let lastPercent = Mutex(-1)
                let sha = try await api.download(href, to: partial) { [weak self] bytes in
                    guard size > 0 else { return }
                    let fraction = min(1, Double(bytes) / Double(size))
                    let percent = Int(fraction * 100)
                    let moved = lastPercent.withLock { last in
                        if last == percent { return false }
                        last = percent
                        return true
                    }
                    if moved { Task { @MainActor in self?.progress(book.id, fraction) } }
                }

                // The hash is the file's identity: a body that does not match is not the
                // book, and must not replace a copy that is.
                if let expected = book.remoteSHA, !expected.isEmpty, sha != expected {
                    files.delete(partial)
                    throw APIError.checksum
                }

                try files.move(partial, into: files.epub(book.id))
                let replaced = book.isDownloaded
                shelf.update(book.id) {
                    $0.localSHA = book.remoteSHA.flatMap { $0.isEmpty ? nil : $0 } ?? sha
                    $0.hasNewContent = replaced
                    $0.downloadFailed = false
                }
                if replaced { outcome.updated.append(book.title) } else { outcome.added.append(book.title) }
            } catch APIError.unauthorized {
                throw APIError.unauthorized
            } catch is CancellationError {
                throw CancellationError()
            } catch let failure as URLError where failure.code == .cancelled {
                throw failure
            } catch {
                shelf.update(book.id) { $0.downloadFailed = true }
            }
        }

        return outcome
    }

    private func progress(_ id: String, _ fraction: Double) {
        guard downloads[id] != nil else { return }
        downloads[id] = fraction
        batch?.fraction = fraction
    }
}

/// One at a time, in the order they asked.
@MainActor
private final class Gate {
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func leave() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }
}
