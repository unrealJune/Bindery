import Foundation
import Testing
@testable import BinderyKit

@Suite struct RecordTests {
    static let bookJSON = """
    {"id":"b1","revision":"r1","title":"Worm","sortTitle":"Worm","authors":["Wildbow"],
     "series":{"name":"Parahumans","index":1.0},"summary":null,"tags":["Web serial"],"chapters":304,
     "addedAt":"2026-08-20T18:12:09Z","updatedAt":"2026-12-06T04:00:11.123Z","somethingNew":{"a":1},
     "source":{"url":"https://example.com","plugin":"wpserial"},"cover":{"href":"/client/v1/books/b1/cover"},
     "files":[{"format":"EPUB","contentType":"application/epub+zip","sizeBytes":10,"sha256":"ABCDEF","href":"/client/v1/books/b1/files/epub"}]}
    """

    @Test func mapsABookAndKeepsWhatTheDeviceKnew() throws {
        let dto = try JSONDecoder().decode(BookDTO.self, from: Data(Self.bookJSON.utf8))

        let fresh = dto.record(over: nil, downloadAll: false)
        #expect(fresh.remoteSHA == "abcdef")
        #expect(fresh.fileHref == "/client/v1/books/b1/files/epub")
        #expect(fresh.seriesName == "Parahumans")
        #expect(!fresh.wanted && !fresh.needsDownload)
        #expect(fresh.addedAt.timeIntervalSince1970 == 1_787_249_529)
        #expect(fresh.updatedAt != .distantPast)

        var old = fresh
        old.wanted = true
        old.localSHA = "abcdef"
        old.downloadFailed = true
        old.lastOpenedAt = .now
        let again = dto.record(over: old, downloadAll: false)
        #expect(again.wanted && again.isDownloaded && !again.needsDownload)
        #expect(again.downloadFailed)
        #expect(again.lastOpenedAt == old.lastOpenedAt)

        // A new file is a new chance: the failure belonged to the old hash.
        old.remoteSHA = "000000"
        #expect(!dto.record(over: old, downloadAll: false).downloadFailed)
        old.localSHA = "000000"
        #expect(dto.record(over: old, downloadAll: false).needsDownload)
    }

    @Test func mapsPositions() throws {
        let exact = try JSONDecoder().decode(PositionDTO.self, from: Data("""
        {"bookId":"b1","locator":{"href":"c.xhtml","spineIndex":3,"progression":0.5,"totalProgression":0.2},
         "percentage":0.2,"readAt":"2026-12-11T22:14:03Z","device":{"id":"d","name":"Pixel"},"mine":false}
        """.utf8)).record()
        #expect(exact?.href == "c.xhtml" && exact?.deviceName == "Pixel" && exact?.approximate == false && exact?.dirty == false)

        let kosync = try JSONDecoder().decode(PositionDTO.self, from: Data("""
        {"bookId":"b1","locator":null,"percentage":1.4,"readAt":"2026-12-11T22:14:03Z","device":{"id":"d","name":"Kindle"},"mine":true}
        """.utf8)).record()
        #expect(kosync?.approximate == true && kosync?.totalProgression == 1 && kosync?.deviceName == nil)

        let nothing = try JSONDecoder().decode(PositionDTO.self, from: Data("""
        {"bookId":"b1","readAt":"2026-12-11T22:14:03Z","device":{"id":"d"}}
        """.utf8)).record()
        #expect(nothing == nil)
    }

    @Test func instantsRoundTrip() {
        let date = Date(timeIntervalSince1970: 1_800_000_000.25)
        #expect(abs(parseInstant(formatInstant(date)).timeIntervalSince(date)) < 0.001)
        #expect(parseInstant("2026-12-11T22:14:03+01:00") == parseInstant("2026-12-11T21:14:03Z"))
        #expect(parseInstant("yesterday") == .distantPast)
    }

    @Test func normalizesAddresses() {
        #expect(BinderyAPI.normalize(" books.example.com/ ")?.absoluteString == "https://books.example.com")
        #expect(BinderyAPI.normalize("http://10.0.0.2:8080/bindery/")?.absoluteString == "http://10.0.0.2:8080/bindery")
        #expect(BinderyAPI.normalize("") == nil)
        #expect(BinderyAPI.normalize("ftp://example.com") == nil)
        #expect(BinderyAPI.major(of: "1.1") == 1)
        #expect(BinderyAPI.major(of: "soon") == nil)

        let api = BinderyAPI(server: "http://h:1/base/", token: "t")
        #expect(try! api?.request("/client/v1/books?page=0&size=2").url?.absoluteString == "http://h:1/base/client/v1/books?page=0&size=2")
    }

    @Test func readsHandoffLinks() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let link = try #require(URL(string: "bindery://position?book=b1&spine=12&p=0.37&t=0.041&at=2026-12-11T22%3A14%3A03Z&from=Kindle%20Shelf"))
        let handoff = try #require(Handoff.parse(link, now: now))

        #expect(handoff.bookID == "b1" && handoff.spineIndex == 12 && handoff.from == "Kindle Shelf")
        #expect(handoff.record.dirty && handoff.record.href == nil)

        // A clock that is ahead must not make the place unbeatable.
        let future = try #require(URL(string: "bindery://position?book=b1&spine=0&p=0&t=0&at=2099-01-01T00%3A00%3A00Z"))
        #expect(Handoff.parse(future, now: now)?.readAt == now)

        for bad in ["bindery://position?book=b1&spine=-1&p=0&t=0&at=2026-12-11T22:14:03Z",
                    "bindery://position?book=b1&spine=1&p=1.5&t=0&at=2026-12-11T22:14:03Z",
                    "bindery://position?book=b1&spine=1&p=0.5&t=0",
                    "bindery://pair?server=a&token=b", "https://example.com/position?book=b1"] {
            #expect(Handoff.parse(URL(string: bad)!, now: now) == nil)
        }
    }

    @Test func readsPairingLinks() {
        let link = URL(string: "bindery://pair?server=https%3A%2F%2Fbooks.example.com&token=abc123")!
        #expect(PairRequest.parse(link) == PairRequest(server: "https://books.example.com", token: "abc123"))
        #expect(PairRequest.parse(URL(string: "bindery://pair?server=x")!) == nil)
    }

    @Test func readsReaderSettingsSavedBeforeTheyGrew() throws {
        let old = #"{"theme":"sepia","font":"serif","textScale":120,"lineHeight":1.6,"margin":32,"justify":true,"paginated":false,"keepScreenOn":false}"#
        let settings = try JSONDecoder().decode(ReaderSettings.self, from: Data(old.utf8))
        #expect(settings.theme == .sepia)
        #expect(settings.font == .serif)
        #expect(settings.textScale == 120)
        #expect(settings.pageTurn == .scroll)
        #expect(!settings.paginated)
        #expect(settings.hyphenate)
        #expect(settings.letterSpacing == nil)
        #expect(settings.usesBookLayout == false)
    }

    @Test func readerSettingsSurviveValuesFromANewerVersion() throws {
        let newer = #"{"theme":"sepia","font":"comicSans","pageTurn":"hologram","paginated":true,"bold":true}"#
        let settings = try JSONDecoder().decode(ReaderSettings.self, from: Data(newer.utf8))
        #expect(settings.theme == .sepia)
        #expect(settings.font == .publisher)
        #expect(settings.pageTurn == PageTurn.standard)
        #expect(settings.bold)
    }

    @Test func readerSettingsRoundTrip() throws {
        var settings = ReaderSettings()
        settings.pageTurn = .slide
        settings.letterSpacing = 0.02
        settings.paragraphIndent = 0
        let back = try JSONDecoder().decode(ReaderSettings.self, from: JSONEncoder().encode(settings))
        #expect(back == settings)

        settings.paginated = false
        #expect(settings.pageTurn == .scroll)
        settings.paginated = true
        #expect(settings.pageTurn == PageTurn.standard)
        settings.resetLayout()
        #expect(settings.usesBookLayout)
    }
}
