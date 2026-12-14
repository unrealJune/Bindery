import Foundation
import Synchronization
import Testing
@testable import BinderyKit

/// A Bindery server small enough to hold in a dictionary.
final class StubServer: URLProtocol, @unchecked Sendable {
    struct Reply { var status = 200; var body = Data(); var headers: [String: String] = [:] }

    nonisolated(unsafe) static var handler: (@Sendable (URLRequest, Data?) -> Reply)?
    nonisolated(unsafe) static var log: [String] = []
    static let lock = NSLock()

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubServer.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            body = data
        }

        let reply = StubServer.lock.withLock {
            StubServer.log.append("\(request.httpMethod ?? "GET") \(request.url?.path ?? "")")
            return StubServer.handler?(request, body) ?? Reply(status: 500)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized) @MainActor struct SyncTests {
    let directory = Fixtures.temporaryDirectory()
    let epub = Fixtures.epub3()

    func book(_ id: String, sha: String, revision: String = "r1") -> String {
        """
        {"id":"\(id)","revision":"\(revision)","title":"Book \(id)","sortTitle":"Book \(id)","addedAt":"2026-01-01T00:00:00Z",
         "updatedAt":"2026-01-01T00:00:00Z","cover":{"href":"/client/v1/books/\(id)/cover"},
         "files":[{"format":"epub","sizeBytes":\(epub.count),"sha256":"\(sha)","href":"/client/v1/books/\(id)/files/epub"}]}
        """
    }

    func paired() -> (Shelf, SyncEngine) {
        let shelf = Shelf(directory: directory, vault: MemoryVault())
        let session = SessionDTO(api: .init(version: "1.1"), server: .init(name: "Test", version: "1"), account: nil, device: DeviceDTO(id: "d", name: "Phone"), capabilities: nil)
        shelf.pair(server: URL(string: "http://stub.test")!, token: "secret", session: session)
        StubServer.log = []
        return (shelf, SyncEngine(shelf: shelf, session: StubServer.session()))
    }

    /// Serves a shelf of `books`, the fixture EPUB for every file, and remembers PUTs.
    func serve(revision: String, books: [String], positions: String = "[]", puts: @escaping @Sendable (String) -> Void = { _ in }) {
        let epub = epub
        StubServer.handler = { request, body in
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer secret" else { return .init(status: 401) }
            let path = request.url!.path
            switch (request.httpMethod ?? "GET", path) {
            case ("GET", "/client/v1/library"):
                if request.value(forHTTPHeaderField: "If-None-Match") == "\"\(revision)\"" { return .init(status: 304) }
                return .init(body: Data("{\"revision\":\"\(revision)\",\"bookCount\":\(books.count)}".utf8))
            case ("GET", "/client/v1/books"):
                return .init(body: Data("{\"revision\":\"\(revision)\",\"total\":\(books.count),\"page\":0,\"pageCount\":1,\"items\":[\(books.joined(separator: ","))]}".utf8))
            case ("GET", "/client/v1/progress"):
                return .init(body: Data("{\"items\":\(positions)}".utf8))
            case ("PUT", _) where path.hasSuffix("/progress"):
                puts(String(decoding: body ?? Data(), as: UTF8.self))
                return .init(status: 404)
            case ("GET", _) where path.hasSuffix("/files/epub"):
                return .init(body: epub)
            case ("GET", _) where path.hasSuffix("/cover"):
                return .init(body: Data([1, 2, 3]))
            default:
                return .init(status: 404)
            }
        }
    }

    @Test func downloadsVerifiesAndKeepsCurrent() async throws {
        let (shelf, engine) = paired()
        let sha = Fixtures.sha256(epub)
        serve(revision: "one", books: [book("a", sha: sha), book("b", sha: String(repeating: "0", count: 64))])

        let first = await engine.sync()
        #expect(first == SyncOutcome(added: ["Book a"]))
        #expect(engine.error == nil && !engine.running)

        let a = try #require(shelf.book("a"))
        #expect(a.isDownloaded && !a.needsDownload && !a.hasNewContent)
        #expect(shelf.coverURL(for: a) != nil)
        #expect(try Epub.open(shelf.files.epub("a")).spine.count == 3)

        // A body that is not the file it claims to be never replaces anything.
        let b = try #require(shelf.book("b"))
        #expect(b.downloadFailed && !b.isDownloaded)
        #expect(!shelf.files.exists(shelf.files.epub("b")) && !shelf.files.exists(shelf.files.partial("b")))

        // Nothing changed: one conditional request for the shelf and no walk.
        StubServer.log = []
        shelf.update("b") { $0.wanted = false }
        await engine.sync()
        #expect(StubServer.log.filter { $0.hasSuffix("/books") }.isEmpty)
        #expect(StubServer.log.contains("GET /client/v1/library"))

        // The serial grew: same book, new hash. And "b" left the shelf.
        shelf.update("a") { $0.localSHA = "stale" }
        serve(revision: "two", books: [book("a", sha: sha, revision: "r2")])
        let second = await engine.sync()
        #expect(second == SyncOutcome(updated: ["Book a"]))
        #expect(shelf.book("a")?.hasNewContent == true)
        #expect(shelf.book("b") == nil && shelf.libraryRevision == "two")

        // It all survives a relaunch.
        shelf.flush()
        let reopened = Shelf(directory: directory, vault: MemoryVault("secret"))
        #expect(reopened.books.map(\.id) == ["a"] && reopened.pairing?.serverName == "Test")
    }

    @Test func leavesChosenBooksAloneAndRespectsMeteredNetworks() async {
        let (shelf, engine) = paired()
        shelf.syncSettings.wifiOnly = true
        engine.isMetered = { true }
        serve(revision: "one", books: [book("a", sha: Fixtures.sha256(epub))])

        #expect(await engine.sync() == SyncOutcome())
        #expect(shelf.book("a")?.isDownloaded == false)

        // Asking for one book by name is a decision about the data plan.
        #expect(await engine.sync(onlyBook: "a") == SyncOutcome(added: ["Book a"]))
    }

    @Test func pushesWhatWasReadHereAndAdoptsWhatWasReadElsewhere() async throws {
        let (shelf, engine) = paired()
        let sha = Fixtures.sha256(epub)
        let sent = Mutex([String]())
        serve(revision: "one", books: [book("a", sha: sha), book("c", sha: sha)], positions: """
        [{"bookId":"a","locator":{"href":"x","spineIndex":2,"progression":0.9,"totalProgression":0.9},"readAt":"2030-01-01T00:00:00Z","device":{"id":"t","name":"iPad"}},
         {"bookId":"c","locator":{"href":"x","spineIndex":1,"progression":0.1,"totalProgression":0.3},"readAt":"2026-06-01T00:00:00Z","device":{"id":"t","name":"iPad"}},
         {"bookId":"elsewhere","percentage":0.5,"readAt":"2026-06-01T00:00:00Z","device":{"id":"t"}}]
        """) { body in sent.withLock { $0.append(body) } }

        await engine.sync()
        let read = Date(timeIntervalSince1970: 1_790_000_000)
        shelf.setPosition(PositionRecord(bookID: "a", href: "OEBPS/text/ch 1.xhtml", spineIndex: 0, progression: 0.5, totalProgression: 0.1, readAt: read, dirty: true))
        shelf.forgetRevision()
        sent.withLock { $0 = [] }
        await engine.sync()

        // What was read here went up, with the time it was read…
        let put = try #require(sent.withLock { $0.first })
        #expect(put.contains("\"spineIndex\":0") && put.contains("2026-09-21"))
        // …and, pushed, gave way to the iPad's later place. "c" came from the iPad too.
        #expect(shelf.position("a")?.spineIndex == 2 && shelf.position("a")?.deviceName == "iPad")
        #expect(shelf.position("c")?.totalProgression == 0.3)
        #expect(shelf.position("elsewhere") == nil)
    }

    @Test func aRefusedTokenStopsSyncingButNotReading() async {
        let (shelf, engine) = paired()
        serve(revision: "one", books: [book("a", sha: Fixtures.sha256(epub))])
        await engine.sync()

        StubServer.handler = { _, _ in .init(status: 401) }
        shelf.forgetRevision()
        #expect(await engine.sync().failed)
        #expect(shelf.pairing?.rejected == true && engine.error != nil)
        #expect(shelf.book("a")?.isDownloaded == true)
        #expect(shelf.api() == nil)
    }

    @Test func handoffsAreAdoptedOnlyWhenNewer() {
        let (shelf, _) = paired()
        let listed = try! JSONDecoder().decode(BookDTO.self, from: Data(book("a", sha: "x").utf8))
        shelf.replaceShelf(with: [listed], revision: "one")

        let early = Handoff(bookID: "a", spineIndex: 1, progression: 0.2, totalProgression: 0.1, readAt: Date(timeIntervalSince1970: 100), from: "Kindle")
        var late = early
        late.readAt = Date(timeIntervalSince1970: 200)
        late.spineIndex = 2

        #expect(shelf.adopt(late))
        #expect(!shelf.adopt(early))
        #expect(shelf.position("a")?.spineIndex == 2 && shelf.dirtyPositions.count == 1)
        #expect(!shelf.adopt(Handoff(bookID: "nope", spineIndex: 0, progression: 0, totalProgression: 0, readAt: .now, from: nil)))
    }
}
