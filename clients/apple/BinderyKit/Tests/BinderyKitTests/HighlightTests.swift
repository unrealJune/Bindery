import Foundation
import Synchronization
import Testing
@testable import BinderyKit

extension SyncTests {
    @MainActor struct Highlights {
        let directory = Fixtures.temporaryDirectory()

        func paired() -> (Shelf, SyncEngine) {
            let shelf = Shelf(directory: directory, vault: MemoryVault())
            pair(shelf)
            StubServer.log = []
            return (shelf, SyncEngine(shelf: shelf, session: StubServer.session()))
        }

        func pair(_ shelf: Shelf, server: String = "http://stub.test") {
            let session = SessionDTO(api: .init(version: "1.2"), server: .init(name: "Test", version: "1"), account: nil, device: DeviceDTO(id: "d", name: "Phone"), capabilities: nil)
            shelf.pair(server: URL(string: server)!, token: "secret", session: session)
        }

        func mark(_ id: String, at: Double = 1_000) -> HighlightRecord {
            HighlightRecord(
                id: id, bookID: "b", text: "the last lamp", before: "before ", after: " after", href: "c.xhtml", spineIndex: 2, progression: 0.5,
                totalProgression: 0.2, chapter: "Two", createdAt: Date(timeIntervalSince1970: at)
            )
        }

        nonisolated static func remote(_ id: String, deleted: Bool = false) -> String {
            """
            {"id":"\(id)","bookId":"b","text":"theirs","note":null,"color":"blue","before":null,"after":null,
             "locator":{"href":null,"spineIndex":1,"progression":0.1,"totalProgression":0.1},"chapter":null,
             "createdAt":"2026-12-11T22:14:03Z","modifiedAt":"2026-12-12T08:01:40.123Z","deleted":\(deleted)}
            """
        }

        @Test func eachAnswerIsActedOn() async {
            let (shelf, engine) = paired()
            ["new", "old", "gone", "lost"].forEach { shelf.add(mark($0)) }
            shelf.deleteHighlight("gone")
            let sent = Mutex([String]())
            StubServer.handler = { _, body in
                sent.withLock { $0.append(String(decoding: body ?? Data(), as: UTF8.self)) }
                return .init(body: Data("""
                {"results":[{"id":"new","status":"stored"},{"id":"old","status":"superseded","highlight":\(Self.remote("old"))},
                 {"id":"gone","status":"not_found"},{"id":"lost","status":"not_found"}]}
                """.utf8))
            }

            await engine.pushReading()
            #expect(shelf.highlights["old"]?.text == "theirs" && shelf.highlights["gone"] == nil)
            // Kept, though the server has nowhere to put it.
            #expect(shelf.highlights["lost"]?.text == "the last lamp")
            #expect(shelf.dirtyHighlights.map(\.id) == ["lost"] && shelf.unsentHighlights == 1)

            // Its book is back on the shelf.
            StubServer.handler = { _, body in
                sent.withLock { $0.append(String(decoding: body ?? Data(), as: UTF8.self)) }
                return .init(body: Data(#"{"results":[{"id":"lost","status":"stored"}]}"#.utf8))
            }
            await engine.pushReading()
            #expect(shelf.dirtyHighlights.isEmpty)
            await engine.pushReading()
            #expect(sent.withLock { $0.count } == 2)
        }

        @Test func aChangeMadeWhileSendingIsStillToBeSent() async {
            let (shelf, _) = paired()
            let sent = mark("a")
            shelf.add(sent)
            shelf.changeHighlight("a", color: "pink", note: " thought of something ")
            shelf.settle(sent, HighlightResultDTO(id: "a", status: "stored"))
            #expect(shelf.dirtyHighlights.map(\.note) == ["thought of something"])

            // Saying the same again is not a change.
            let at = shelf.highlights["a"]?.modifiedAt
            shelf.changeHighlight("a", color: "pink", note: "thought of something")
            #expect(shelf.highlights["a"]?.modifiedAt == at)
        }

        @Test func whatWasMarkedElsewhereArrivesFromWhereTheLastSyncStopped() async {
            let (shelf, engine) = paired()
            shelf.add(mark("mine"))
            var removed = mark("removed")
            removed.dirty = false
            shelf.add(removed)
            let asked = Mutex([String?]())
            StubServer.handler = { request, _ in
                // An answer that settles nothing leaves "mine" unsent.
                if request.httpMethod == "POST" { return .init(body: Data("{\"results\":[]}".utf8)) }
                asked.withLock { $0.append(request.url?.query()) }
                return .init(body: Data("{\"items\":[\(Self.remote("new")),\(Self.remote("mine")),\(Self.remote("removed", deleted: true))],\"cursor\":\"77\",\"more\":false}".utf8))
            }

            await engine.refreshHighlights()
            #expect(shelf.highlights["new"]?.swatch == .blue && shelf.highlights["removed"] == nil)
            #expect(shelf.highlights["mine"]?.text == "the last lamp")

            // It survives a relaunch, and so does where to ask from.
            shelf.flush()
            let reopened = Shelf(directory: directory, vault: MemoryVault("secret"))
            #expect(reopened.highlights.count == 2 && reopened.highlightCursor == "77")
            await engine.refreshHighlights()
            #expect(asked.withLock { $0 } == [nil, "since=77"])
        }

        @Test func aServerOlderThanHighlightsCostsNothing() async {
            let (shelf, engine) = paired()
            shelf.add(mark("a"))
            StubServer.handler = { _, _ in .init(status: 404) }
            await engine.refreshHighlights()
            #expect(shelf.dirtyHighlights.count == 1 && StubServer.log == ["POST /client/v1/highlights", "GET /client/v1/highlights"])
            #expect(engine.error == nil)
        }

        /// A proxy that lets only reading through answers the sending itself, with a 404.
        @Test func sendingBlockedOnTheWayIsSaidAndWhatIsElsewhereStillArrives() async {
            let (shelf, engine) = paired()
            shelf.add(mark("a"))
            StubServer.handler = { request, _ in
                if request.httpMethod == "POST" { return .init(status: 404) }
                return .init(body: Data("{\"items\":[\(Self.remote("new"))],\"cursor\":\"77\",\"more\":false}".utf8))
            }
            await engine.refreshHighlights()
            #expect(shelf.highlights["new"] != nil && shelf.dirtyHighlights.map(\.id) == ["a"])
            #expect(engine.error?.contains("highlights") == true)
        }

        @Test func aPositionTheServerRefusesDoesNotHoldBackHighlights() async {
            let (shelf, engine) = paired()
            shelf.add(mark("a"))
            shelf.setPosition(PositionRecord(bookID: "b", href: nil, spineIndex: 0, progression: 0.5, totalProgression: 0.5, readAt: .now, dirty: true))
            StubServer.handler = { request, _ in
                if request.httpMethod == "PUT" { return .init(status: 400) }
                return .init(body: Data(#"{"results":[{"id":"a","status":"stored"}]}"#.utf8))
            }
            await engine.pushReading()
            #expect(shelf.dirtyHighlights.isEmpty && shelf.dirtyPositions.count == 1)
        }

        @Test func pairingAgainWithTheSameServerKeepsWhatWasWrittenMeanwhile() {
            let (shelf, _) = paired()
            shelf.add(mark("a"))
            pair(shelf)
            #expect(shelf.dirtyHighlights.count == 1)
            pair(shelf, server: "http://other.test")
            #expect(shelf.highlights.isEmpty)
        }
    }
}

@Suite struct PassageTests {
    @Test func aPassageIsFoundInTheChapterItMovedTo() {
        let chapters = ["Foreword", "One: the lamps along the road went out", "Two", "the lamps along the road"].map(Passages.squeeze)
        func passage(_ id: String, _ text: String, _ at: Int) -> HighlightRecord {
            HighlightRecord(id: id, bookID: "b", text: text, spineIndex: at, progression: 0, totalProgression: 0)
        }
        let placed = Passages.place(
            [passage("here", "the lamps\nalong", 1), passage("moved", "the lamps along\u{A0}the r\u{AD}oad", 0),
             passage("short", "Two", 0), passage("edited", "a sentence the author took out", 1)],
            chapters: chapters.count, expected: \.spineIndex, text: { chapters[$0] }
        )
        #expect(placed == ["here": 1, "moved": 1, "short": nil, "edited": nil] as [String: Int?])
    }

    @Test func entitiesAreReadAsThePageReadsThem() {
        #expect(ChapterText.decode("Caf&eacute; &Agrave; &yuml; &#233; &unknown;") == "Café À ÿ é &unknown;")
    }
}
