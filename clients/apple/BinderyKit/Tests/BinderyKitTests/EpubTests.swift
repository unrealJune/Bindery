import Foundation
import Testing
@testable import BinderyKit

@Suite struct EpubTests {
    @Test func readsAnEpub3() throws {
        let epub = try Epub.open(data: Fixtures.epub3())

        #expect(epub.title == "The Fixture")
        // The item the manifest lists but the archive lacks is left out, not fatal.
        #expect(epub.spine.map(\.href) == ["OEBPS/text/ch 1.xhtml", "OEBPS/text/ch 2.xhtml", "OEBPS/text/ch 3.xhtml"])
        #expect(epub.toc.map(\.title) == ["Chapter 1", "A beginning", "Chapter 2", "Chapter 3"])
        #expect(epub.toc.map(\.depth) == [0, 1, 0, 0])
        #expect(epub.toc[1].fragment == "top")
        #expect(epub.chapterTitle(at: 2) == "Chapter 3")
    }

    @Test func readsAnEpub2() throws {
        let epub = try Epub.open(data: Fixtures.epub2())

        #expect(epub.title == "Old Style")
        #expect(epub.spine.count == 2)
        #expect(epub.toc.map(\.title) == ["Part One", "Its second half"])
        #expect(epub.toc.map(\.spineIndex) == [0, 1])
        #expect(epub.toc[1].depth == 1)
    }

    @Test func servesDeflatedFilesWhateverTheirCase() throws {
        let epub = try Epub.open(data: Fixtures.epub3())
        let chapter = try #require(epub.resource("oebps/TEXT/ch 2.xhtml"))

        #expect(chapter.mediaType == "application/xhtml+xml")
        #expect(String(decoding: chapter.data, as: UTF8.self).contains("<h1 id=\"top\">Chapter 2</h1>"))
        #expect(epub.resource("OEBPS/text/missing.xhtml") == nil)
    }

    @Test func weighsTheSpineBySize() throws {
        let epub = try Epub.open(data: Fixtures.epub3())

        #expect(epub.spine[0].start == 0)
        #expect(abs(epub.spine.map(\.weight).reduce(0, +) - 1) < 1e-9)
        #expect(epub.spine[2].weight > epub.spine[0].weight)

        let total = epub.totalProgression(spineIndex: 1, progression: 0.5)
        let place = epub.locate(total)
        #expect(place.spineIndex == 1)
        #expect(abs(place.progression - 0.5) < 1e-9)
        #expect(epub.locate(1).spineIndex == 2)
        #expect(epub.locate(-3).spineIndex == 0)
    }

    @Test func resolvesALocatorByPathThenIndexThenFraction() throws {
        let epub = try Epub.open(data: Fixtures.epub3())
        func position(href: String?, spine: Int, approximate: Bool = false) -> PositionRecord {
            PositionRecord(bookID: "b", href: href, spineIndex: spine, progression: 0.25, totalProgression: 0.99, readAt: .now, dirty: false, approximate: approximate)
        }

        // The path wins over a stale index: chapters were added before it.
        #expect(epub.resolve(position(href: "OEBPS/text/ch 3.xhtml", spine: 0)).spineIndex == 2)
        #expect(epub.resolve(position(href: "OEBPS/text/removed.xhtml", spine: 1)).spineIndex == 1)
        #expect(epub.resolve(position(href: nil, spine: 40)).spineIndex == 2)
        #expect(epub.resolve(position(href: "OEBPS/text/ch 1.xhtml", spine: 0, approximate: true)).spineIndex == 2)
    }

    @Test func refusesWhatIsNotABook() {
        #expect(throws: EpubError.self) { try Epub.open(data: Data("not a zip at all, sorry".utf8)) }
        #expect(throws: EpubError.self) { try Epub.open(data: Fixtures.zip([("hello.txt", "hi")])) }
    }

    @Test func resolvesPaths() {
        #expect(Epub.resolvePath(base: "OEBPS/text", href: "../images/a%20b.png#x") == "OEBPS/images/a b.png")
        #expect(Epub.resolvePath(base: "OEBPS", href: "/root.xhtml") == "root.xhtml")
        #expect(Epub.resolvePath(base: "", href: "./a/./b.xhtml") == "a/b.xhtml")
    }

    @Test func injectsIntoAChapter() {
        func inject(_ html: String) -> String {
            String(decoding: ChapterDocument.inject(Data(html.utf8), stylesheet: "x://reader.css"), as: UTF8.self)
        }

        #expect(inject("<html><head><title>t</title></head><body/></html>").contains("href=\"x://reader.css\"/></head>"))
        #expect(inject("<html><HEAD/><body/></html>").contains("<head><meta name=\"viewport\""))
        #expect(inject("<html lang=\"en\"><body/></html>").hasPrefix("<html lang=\"en\"><head>"))
        #expect(inject("just words").hasPrefix("<html><head>"))

        let latin = Data("<?xml version=\"1.0\" encoding=\"iso-8859-1\"?><html><head></head><body>caf\u{e9}</body></html>".unicodeScalars.map { UInt8($0.value) })
        let out = String(decoding: ChapterDocument.inject(latin, stylesheet: "s"), as: UTF8.self)
        #expect(out.contains("café") && out.contains("encoding=\"utf-8\""))
    }
}
