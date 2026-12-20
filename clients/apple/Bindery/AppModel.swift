import BinderyKit
import Network
import SwiftUI
import UserNotifications
#if os(iOS)
import BackgroundTasks
#endif

/// The one object the screens share: the shelf, the sync engine, and where the app is.
@Observable
final class AppModel {
    static let refreshTask = "com.unrealjune.bindery.refresh"

    /// The one model. The system hands push tokens and pushes to an app delegate it makes
    /// itself, which has no other way to find what the scenes are showing.
    static let shared = AppModel()

    let shelf: Shelf
    let sync: SyncEngine

    /// A pairing link was opened; the person is asked before it is trusted.
    var pairRequest: PairRequest?
    var showingPairing = false
    /// The book open in the reader (iPhone and iPad; a Mac opens a window instead).
    var reading: ReadingSession?
    /// Set to send the main window to a book's page — after a handoff, or a notification.
    var revealBook: String?
    var notice: String?

    @ObservationIgnored var openReaderWindow: ((String) -> Void)?
    @ObservationIgnored private let network = NWPathMonitor()
    @ObservationIgnored private var metered = false
    @ObservationIgnored private var active = true
    #if os(iOS)
    @ObservationIgnored private let island = DownloadIsland()
    #endif

    struct ReadingSession: Identifiable, Hashable { let id: String }

    init(shelf: Shelf = .standard()) {
        self.shelf = shelf
        self.sync = SyncEngine(shelf: shelf)

        network.pathUpdateHandler = { [weak self] path in
            let metered = path.isExpensive || path.isConstrained
            Task { @MainActor in self?.metered = metered }
        }
        network.start(queue: .global(qos: .utility))
        sync.isMetered = { [weak self] in self?.metered ?? false }

        Task {
            try? await Task.sleep(for: .seconds(1))
            ReaderWeb.prewarm()
        }

        #if DEBUG
        // For screenshots and UI work: BINDERY_SERVER and BINDERY_TOKEN pair a fresh
        // install on launch (see Tools/mock-server.py).
        let environment = ProcessInfo.processInfo.environment
        if shelf.pairing == nil, let server = environment["BINDERY_SERVER"], let token = environment["BINDERY_TOKEN"] {
            Task { try? await self.pair(server: server, token: token) }
        }
        #endif

        #if os(iOS)
        // The Dynamic Island follows the downloads, whoever started them.
        Task { [weak self, sync, island] in
            for await batch in Observations({ sync.batch }) {
                guard let self else { return }
                await island.show(batch, server: self.shelf.pairing?.serverName ?? "Bindery", enabled: self.shelf.syncSettings.liveActivity)
            }
        }
        #endif
    }

    // ------------------------------------------------------------------ syncing

    /// - Parameter onlyBook: download just this book, on any network: the person asked.
    func refresh(onlyBook: String? = nil) async {
        guard shelf.pairing != nil else { return }
        let outcome = await sync.sync(onlyBook: onlyBook)
        if !active { await announce(outcome) }
    }

    func download(_ id: String) {
        shelf.setWanted(id, true)
        Task { await refresh(onlyBook: id) }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            active = true
            registerForPush()
            Task { await refresh() }
        case .background:
            active = false
            shelf.flush()
            scheduleBackgroundRefresh()
            Task { await sync.pushReading() }
        default:
            break
        }
    }

    func scheduleBackgroundRefresh() {
        #if os(iOS)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshTask)
        guard shelf.pairing != nil, shelf.syncSettings.backgroundRefresh else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshTask)
        request.earliestBeginDate = .now + 60 * 60
        try? BGTaskScheduler.shared.submit(request)
        #endif
    }

    /// The system woke the app to look for new chapters.
    func backgroundRefresh() async {
        scheduleBackgroundRefresh()
        let outcome = await sync.sync()
        shelf.flush()
        await announce(outcome)
    }

    private func announce(_ outcome: SyncOutcome) async {
        guard shelf.syncSettings.notifyUpdates, !outcome.updated.isEmpty else { return }
        // The server already said so, and sooner (CLIENT-API.md §3.7).
        guard !serverPushes else { return }
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().authorizationStatus == .authorized else { return }

        let content = UNMutableNotificationContent()
        content.title = outcome.updated.count == 1 ? "New chapters" : "New chapters in \(outcome.updated.count) books"
        content.body = outcome.updated.formatted(.list(type: .and))
        content.sound = nil
        try? await center.add(UNNotificationRequest(identifier: "new-chapters", content: content, trigger: nil))
    }

    func askToNotify() {
        Task {
            let center = UNUserNotificationCenter.current()
            if await center.notificationSettings().authorizationStatus == .notDetermined {
                _ = try? await center.requestAuthorization(options: [.alert, .badge])
            }
            registerForPush()
        }
    }

    // ------------------------------------------------------------------ push

    /// Whether the server has this device's push token, and so tells it about new chapters
    /// itself. Kept across launches: a background sync needs to know without asking.
    private(set) var serverPushes: Bool {
        get { UserDefaults.standard.bool(forKey: "push.registered") }
        set { UserDefaults.standard.set(newValue, forKey: "push.registered") }
    }

    /// Asks the system for a push token, when the person wants to hear about new chapters
    /// and has let the app notify them. Every launch: tokens change, and servers forget.
    func registerForPush() {
        #if os(iOS)
        guard shelf.pairing != nil, shelf.syncSettings.notifyUpdates else { return }
        Task {
            guard await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .authorized else { return }
            UIApplication.shared.registerForRemoteNotifications()
        }
        #endif
    }

    func pushTokenArrived(_ token: Data) async {
        guard shelf.syncSettings.notifyUpdates, let api = shelf.api() else { return }
        let profile = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision").flatMap { try? Data(contentsOf: $0) }
        serverPushes = await Push.register(token, with: api, provisioningProfile: profile)
    }

    func pushUnavailable() {
        serverPushes = false
    }

    /// The person switched new-chapter notifications off: the server is told to stop.
    func stopPush() {
        guard serverPushes, let api = shelf.api() else { return }
        serverPushes = false
        Task { try? await api.unregisterPush() }
    }

    /// The server said a book has new content. It has told the person; this fetches it.
    func pushArrived() async {
        guard shelf.pairing != nil else { return }
        _ = await sync.sync()
        shelf.flush()
    }

    // ------------------------------------------------------------------ reading

    func read(_ id: String) {
        guard let book = shelf.book(id) else { return }
        guard book.isDownloaded else {
            download(id)
            return
        }
        #if os(macOS)
        openReaderWindow?(id)
        #else
        reading = ReadingSession(id: id)
        #endif
    }

    // ------------------------------------------------------------------ links

    func open(_ url: URL) {
        if let request = PairRequest.parse(url) {
            pairRequest = request
            showingPairing = true
        } else if let handoff = Handoff.parse(url) {
            // Between two devices of one person: a book not on this shelf is ignored, and
            // so is a place older than the one already held (CLIENT-API.md §4.6).
            guard let book = shelf.book(handoff.bookID) else {
                notice = "That book isn't on this shelf."
                return
            }
            if shelf.adopt(handoff) {
                Task { await sync.pushReading() }
                notice = "Picked up \(book.title) from \(handoff.from ?? "another device")."
                if book.isDownloaded { read(book.id) } else { revealBook = book.id }
            } else {
                notice = "This device is already further along in \(book.title)."
            }
        }
    }

    // ------------------------------------------------------------------ pairing

    enum PairFailure: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let text) = self { text } else { nil } }
    }

    func pair(server: String, token: String) async throws {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let api = BinderyAPI(server: server, token: token) else {
            throw PairFailure.message("That doesn't look like a web address.")
        }

        let session: SessionDTO
        do {
            session = try await api.sessionInfo()
        } catch APIError.unauthorized {
            throw PairFailure.message("The server didn't accept that token. Issue a new one under Readers and try again.")
        } catch APIError.status(404) {
            throw PairFailure.message("That address answered, but it isn't a Bindery server new enough for this app.")
        } catch APIError.status(let status) {
            throw PairFailure.message("The server answered with an error (\(status)).")
        } catch is URLError {
            throw PairFailure.message("Couldn't reach that address. Check it, and that this device is on the right network.")
        } catch {
            throw PairFailure.message("That address answered, but not like a Bindery server.")
        }

        guard BinderyAPI.major(of: session.api.version) == BinderyAPI.supportedMajor else {
            throw PairFailure.message("That server speaks a newer version of the Bindery API than this app. Update the app.")
        }

        if let old = shelf.pairing, !shelf.isSamePairing(server: api.base, session: session) {
            await sync.pushReading()
            guard shelf.unsentHighlights == 0 else {
                throw PairFailure.message(
                    "Some highlights have not reached \(old.serverName) yet. Sync with it first, or unpair in Settings to leave them behind."
                )
            }
        }

        shelf.pair(server: api.base, token: token, session: session)
        sync.clearError()
        showingPairing = false
        pairRequest = nil
        askToNotify()
        Task { await refresh() }
    }

    func unpair() {
        reading = nil
        // While there is still a token to say it with.
        stopPush()
        shelf.unpair()
        sync.clearError()
        scheduleBackgroundRefresh()
    }
}

// ---------------------------------------------------------------------- derived shelves

extension AppModel {
    func progress(_ book: BookRecord) -> Double? { shelf.positions[book.id]?.totalProgression }

    /// The book to offer first: the one most recently read and not finished.
    var current: BookRecord? {
        shelf.books
            .filter { $0.lastOpenedAt != nil && $0.isDownloaded && ((progress($0) ?? 0) < 0.995 || $0.hasNewContent) }
            .max { ($0.lastOpenedAt ?? .distantPast) < ($1.lastOpenedAt ?? .distantPast) }
    }

    var recentlyRead: [BookRecord] {
        shelf.books.filter { $0.lastOpenedAt != nil }
            .sorted { ($0.lastOpenedAt ?? .distantPast) > ($1.lastOpenedAt ?? .distantPast) }
    }

    var withNewChapters: [BookRecord] {
        shelf.books.filter(\.hasNewContent).sorted { $0.updatedAt > $1.updatedAt }
    }

    var recentlyAdded: [BookRecord] {
        Array(shelf.books.sorted { $0.addedAt > $1.addedAt }.prefix(18))
    }

    /// Tags, most used first.
    var tags: [(name: String, count: Int)] {
        var counts = [String: Int]()
        for book in shelf.books { for tag in book.tags { counts[tag, default: 0] += 1 } }
        return counts.map { ($0.key, $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func search(_ query: String) -> [BookRecord] {
        let words = query.split(separator: " ").map { $0.lowercased() }
        guard !words.isEmpty else { return [] }
        return shelf.books.filter { book in
            let haystack = ([book.title, book.seriesName ?? ""] + book.authors + book.tags).joined(separator: " ").lowercased()
            return words.allSatisfy { haystack.localizedStandardContains($0) }
        }
    }
}
