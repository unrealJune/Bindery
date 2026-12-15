import Foundation
import Testing
@testable import BinderyKit

@Suite struct SearchTests {
    @Test func nestsTheContents() throws {
        let epub = try Epub.open(data: Fixtures.epub3())
        let tree = epub.tocTree
        #expect(tree.map(\.entry.title) == ["Chapter 1", "Chapter 2", "Chapter 3"])
        #expect(tree[0].children.map(\.entry.title) == ["A beginning"])
        #expect(tree[0].nested?.count == 1)
        #expect(tree[1].nested == nil)
        #expect(epub.tocAncestors(of: 1) == [0])
        #expect(epub.tocAncestors(of: 2) == [])
    }

    @Test func plainTextSkipsMarkupAndDecodesEntities() {
        let html = """
        <?xml version="1.0"?><html><head><title>Not this</title><style>p{color:red}</style></head>
        <body><h1>One</h1><p>Caf&#233; &amp; <em>tea</em>&nbsp;&mdash;   done</p><script>nope()</script><p>Two</p></body></html>
        """
        #expect(ChapterText.plain(Data(html.utf8)) == "One Café & tea — done Two")
    }

    @Test func findsEveryOccurrenceInOrder() throws {
        let epub = try Epub.open(data: Fixtures.epub3())
        let hits = epub.search("stormy")
        #expect(!hits.isEmpty)
        #expect(hits.first?.spineIndex == 0)
        #expect(hits.first?.occurrence == 0)
        #expect(hits.allSatisfy { $0.snippet[$0.match].lowercased() == "stormy" })
        // In reading order: by chapter, then by occurrence.
        #expect(hits == hits.sorted { ($0.spineIndex, $0.occurrence) < ($1.spineIndex, $1.occurrence) })
        #expect(epub.search("p").isEmpty)
        #expect(epub.search("stormy", limit: 2).count == 2)
    }
}
