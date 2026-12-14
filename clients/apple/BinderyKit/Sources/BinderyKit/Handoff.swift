import Foundation

/// A place handed over by another of the person's devices as a link — in practice a QR code
/// on an e-reader with no network (docs/CLIENT-API.md §4.6).
public struct Handoff: Sendable, Equatable {
    public var bookID: String
    public var spineIndex: Int
    public var progression: Double
    public var totalProgression: Double
    public var readAt: Date
    public var from: String?

    /// The position this becomes here: this device's own reading, still to be pushed.
    public var record: PositionRecord {
        PositionRecord(
            bookID: bookID, href: nil, spineIndex: spineIndex, progression: progression,
            totalProgression: totalProgression, readAt: readAt, dirty: true, deviceName: from
        )
    }

    /// Reads `bindery://position?…`, or nil for anything that is not a whole, sane one.
    public static func parse(_ url: URL, now: Date = .now) -> Handoff? {
        guard url.scheme?.lowercased() == "bindery", url.host() == "position",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        let values = Dictionary(items.compactMap { item in item.value.map { (item.name, $0) } }, uniquingKeysWith: { first, _ in first })

        guard let book = values["book"], !book.trimmingCharacters(in: .whitespaces).isEmpty, book.count <= 64,
              let spine = values["spine"].flatMap(Int.init), spine >= 0,
              let progression = values["p"].flatMap(Double.init), (0...1).contains(progression),
              let total = values["t"].flatMap(Double.init), (0...1).contains(total),
              let stamp = values["at"] else { return nil }

        let at = parseInstant(stamp)
        guard at != .distantPast else { return nil }

        let from = values["from"].flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : String($0.prefix(80)) }
        // A clock that is ahead must not make this place unbeatable.
        return Handoff(bookID: book, spineIndex: spine, progression: progression, totalProgression: total, readAt: min(at, now), from: from)
    }
}

/// `bindery://pair?server=…&token=…` — the link the Readers page renders (§2.1).
public struct PairRequest: Sendable, Equatable, Identifiable {
    public var server: String
    public var token: String
    public var id: String { server + "\u{1f}" + token }

    public init(server: String, token: String) {
        self.server = server
        self.token = token
    }

    public static func parse(_ url: URL) -> PairRequest? {
        guard url.scheme?.lowercased() == "bindery", url.host() == "pair",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let server = items.first(where: { $0.name == "server" })?.value, !server.isEmpty,
              let token = items.first(where: { $0.name == "token" })?.value, !token.isEmpty else { return nil }
        return PairRequest(server: server, token: token)
    }
}
