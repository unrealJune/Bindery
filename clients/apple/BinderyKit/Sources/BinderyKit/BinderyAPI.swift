import CryptoKit
import Foundation

public enum APIError: Error, Equatable, Sendable {
    /// The token was refused: stop syncing, keep reading, ask to be paired again.
    case unauthorized
    case status(Int)
    /// The server answered, but not in a way this version understands.
    case unreadable
    case badLink(String)
    case checksum
    case shelfKeptChanging
}

public enum LibraryCheck: Sendable {
    case unchanged
    case changed(LibraryDTO)
}

/// One paired server. Stateless: every call takes nothing but what the contract needs, so
/// the same type serves pairing (before anything is stored) and syncing.
public struct BinderyAPI: Sendable {
    public static let supportedMajor = 1

    public let base: URL
    private let token: String
    private let session: URLSession

    public init?(server: String, token: String, session: URLSession = BinderyAPI.defaultSession) {
        guard let base = BinderyAPI.normalize(server) else { return nil }
        self.base = base
        self.token = token
        self.session = session
    }

    public static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 30
        configuration.waitsForConnectivity = false
        // The shelf has its own conditional request; a second cache would only confuse it.
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    /// What a person types becomes a base URL: a scheme if they left it off, no trailing slash.
    public static func normalize(_ input: String) -> URL? {
        var trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: withScheme), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host(), !host.isEmpty else { return nil }
        return url
    }

    public static func major(of version: String) -> Int? {
        Int(version.split(separator: ".").first ?? "")
    }

    // ------------------------------------------------------------------ resources

    public func sessionInfo() async throws -> SessionDTO { try await get("/client/v1/") }

    public func library(knownRevision: String?) async throws -> LibraryCheck {
        var request = try request("/client/v1/library")
        if let knownRevision, !knownRevision.isEmpty {
            request.setValue("\"\(knownRevision)\"", forHTTPHeaderField: "If-None-Match")
        }
        let (data, response) = try await session.data(for: request)
        if (response as? HTTPURLResponse)?.statusCode == 304 { return .unchanged }
        try check(response)
        return .changed(try decode(data))
    }

    public func books(page: Int, size: Int = 200) async throws -> BookPageDTO {
        try await get("/client/v1/books?page=\(page)&size=\(size)")
    }

    public func positions() async throws -> [PositionDTO] {
        let list: PositionListDTO = try await get("/client/v1/progress")
        return list.items ?? []
    }

    /// The newest position for one book among the person's devices; nil when there is none.
    public func position(bookID: String) async throws -> PositionDTO? {
        let (data, response) = try await session.data(for: try request("/client/v1/books/\(bookID)/progress"))
        if (response as? HTTPURLResponse)?.statusCode == 404 { return nil }
        try check(response)
        return try decode(data)
    }

    @discardableResult
    public func putPosition(bookID: String, _ write: PositionWriteDTO) async throws -> PositionDTO? {
        var request = try request("/client/v1/books/\(bookID)/progress")
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(write)
        let (data, response) = try await session.data(for: request)
        // A book that has left the shelf has no position to keep; that is not a failure.
        if (response as? HTTPURLResponse)?.statusCode == 404 { return nil }
        try check(response)
        return try decode(data)
    }

    /// What has changed since `cursor`, or every highlight when there is none.
    public func highlights(since cursor: String?) async throws -> HighlightPageDTO {
        try await get("/client/v1/highlights" + (cursor.map { "?since=\($0)" } ?? ""))
    }

    public func sendHighlights(_ items: [HighlightWriteDTO]) async throws -> [HighlightResultDTO] {
        var request = try request("/client/v1/highlights")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(HighlightBatchDTO(items: items))
        let (data, response) = try await session.data(for: request)
        try check(response)
        let answer: HighlightResultsDTO = try decode(data)
        return answer.results ?? []
    }

    /// Where the server should push news of the shelf to this device (§3.7).
    public func registerPush(token: String, environment: String) async throws {
        var request = try request("/client/v1/device/push")
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(PushRegistrationDTO(provider: Push.provider, token: token, environment: environment))
        let (_, response) = try await session.data(for: request)
        try check(response)
    }

    public func unregisterPush() async throws {
        var request = try request("/client/v1/device/push")
        request.httpMethod = "DELETE"
        let (_, response) = try await session.data(for: request)
        try check(response)
    }

    /// Streams `href` into `target`, returning the lowercase hex SHA-256 of what was written.
    /// The caller verifies it and moves the file into place; this never touches the real copy.
    public func download(_ href: String, to target: URL, onProgress: (@Sendable (Int64) -> Void)? = nil) async throws -> String {
        let (bytes, response) = try await session.bytes(for: try request(href))
        try check(response)

        FileManager.default.createFile(atPath: target.path, contents: nil)
        let handle = try FileHandle(forWritingTo: target)
        defer { try? handle.close() }

        var hasher = SHA256()
        var buffer = [UInt8]()
        buffer.reserveCapacity(1 << 16)
        var total: Int64 = 0

        func flush() throws {
            guard !buffer.isEmpty else { return }
            hasher.update(data: buffer)
            try handle.write(contentsOf: buffer)
            total += Int64(buffer.count)
            buffer.removeAll(keepingCapacity: true)
            onProgress?(total)
        }

        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 1 << 16 { try flush() }
        }
        try flush()

        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // ------------------------------------------------------------------ plumbing

    /// Links in the contract are server-relative; resolve them against the paired address.
    func request(_ path: String) throws -> URLRequest {
        var prefix = base.absoluteString
        while prefix.hasSuffix("/") { prefix.removeLast() }
        guard let url = URL(string: prefix + "/" + path.drop(while: { $0 == "/" })) else { throw APIError.badLink(path) }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json, */*", forHTTPHeaderField: "Accept")
        return request
    }

    private func get<T: Decodable>(_ path: String) async throws -> T {
        let (data, response) = try await session.data(for: try request(path))
        try check(response)
        return try decode(data)
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: data) } catch { throw APIError.unreadable }
    }

    private func check(_ response: URLResponse) throws {
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw APIError.unreadable }
        switch status {
        case 200..<300: return
        case 401, 403: throw APIError.unauthorized
        default: throw APIError.status(status)
        }
    }
}
