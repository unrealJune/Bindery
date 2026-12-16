import Testing
@testable import BinderyKit

@Suite struct ScrubTests {
    private let track = 30.0...370.0

    @Test(arguments: [0.0, 0.02, 0.5, 0.89, 1.0]) func reachesBothEndsFromTheMiddle(from: Double) {
        var scrub = Scrub(from: from, at: 200, track: track, chapters: [])
        #expect(scrub.total == from)
        _ = scrub.move(to: 30)
        #expect(scrub.total == 0)
        _ = scrub.move(to: 370)
        #expect(scrub.total == 1)
        _ = scrub.move(to: 200)
        #expect(scrub.total == from)
    }

    @Test func stepsAndDoesNotChatter() {
        var scrub = Scrub(from: 0.5, at: 200, track: track, chapters: [])
        #expect(scrub.move(to: 203) == nil)
        #expect(scrub.move(to: 206) == .stop)
        let there = scrub.total
        #expect(there > 0.5)
        // Back over halfway by a hair: still there.
        #expect(scrub.move(to: 203.2) == nil)
        #expect(scrub.total == there)
        #expect(scrub.move(to: 200) == .stop)
        #expect(scrub.total == 0.5)
    }

    @Test func stopsExactlyOnChaptersAndFeelsTheOnesItPasses() {
        var scrub = Scrub(from: 0.5, at: 200, track: track, chapters: [0, 0.25, 0.75])
        #expect(scrub.stops.contains { $0.total == 0.25 && $0.landmark })
        #expect(scrub.move(to: 285) == .landmark)
        #expect(scrub.total == 0.75)
        #expect(scrub.move(to: 300) == .stop)
        #expect(scrub.move(to: 250) == .landmark)
    }

    @Test func manyChaptersKeepTheirDistance() {
        let scrub = Scrub(from: 0.3, at: 200, track: track, chapters: (0..<400).map { Double($0) / 400 })
        let inner = scrub.stops.dropFirst().dropLast()
        #expect(zip(inner, inner.dropFirst()).allSatisfy { $1.x - $0.x >= 4.1 })
    }

    @Test func chapterStartsAreWhatTheContentsName() throws {
        let epub = try Epub.open(data: Fixtures.epub3())
        #expect(epub.chapterStarts.first == 0)
        #expect(epub.chapterStarts == epub.chapterStarts.sorted())
        for start in epub.chapterStarts { #expect(epub.locate(start).progression == 0) }
    }
}
