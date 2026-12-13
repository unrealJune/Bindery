import CryptoKit
import Foundation
@testable import BinderyKit

/// Builds real EPUBs with the system's `zip`, so the reader is tested against deflated
/// archives made by something other than itself.
enum Fixtures {
    static func temporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "bindery-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func zip(_ files: [(String, String)]) -> Data {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "src", directoryHint: .isDirectory)

        for (path, body) in files {
            let url = source.appending(path: path)
            try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try! Data(body.utf8).write(to: url)
        }

        let archive = root.appending(path: "book.epub")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = source
        process.arguments = ["-q", "-r", "-X", archive.path, "."]
        try! process.run()
        process.waitUntilExit()
        return try! Data(contentsOf: archive)
    }

    static let container = """
    <?xml version="1.0"?>
    <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
      <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
    </container>
    """

    static func chapter(_ title: String, paragraphs: Int) -> String {
        """
        <?xml version="1.0" encoding="utf-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>\(title)</title></head>
        <body><h1 id="top">\(title)</h1>\(String(repeating: "<p>It was a dark and stormy night; the rain fell in torrents.</p>", count: paragraphs))</body></html>
        """
    }

    /// An EPUB 3 with a nav document, a nested entry, and a chapter in a subdirectory.
    static func epub3(chapters: Int = 3) -> Data {
        var files = [("META-INF/container.xml", container)]
        var manifest = ""
        var spine = ""
        var nav = ""
        for index in 1...chapters {
            files.append(("OEBPS/text/ch \(index).xhtml", chapter("Chapter \(index)", paragraphs: index * 20)))
            manifest += "<item id=\"c\(index)\" href=\"text/ch%20\(index).xhtml\" media-type=\"application/xhtml+xml\"/>"
            spine += "<itemref idref=\"c\(index)\"/>"
            nav += "<li><a href=\"text/ch%20\(index).xhtml\">Chapter&nbsp;\(index)</a>"
            if index == 1 { nav += "<ol><li><a href=\"text/ch%201.xhtml#top\">A beginning</a></li></ol>" }
            nav += "</li>"
        }
        files.append(("OEBPS/nav.xhtml", """
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><body>
        <nav epub:type="landmarks"><ol><li><a href="nowhere.xhtml">Nowhere</a></li></ol></nav>
        <nav epub:type="toc"><h2>Contents</h2><ol>\(nav)</ol></nav></body></html>
        """))
        files.append(("OEBPS/content.opf", """
        <?xml version="1.0"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>The Fixture</dc:title></metadata>
          <manifest><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>\(manifest)
            <item id="gone" href="text/gone.xhtml" media-type="application/xhtml+xml"/></manifest>
          <spine>\(spine)<itemref idref="gone"/></spine>
        </package>
        """))
        return zip(files)
    }

    /// An EPUB 2: prefixed element names and an NCX.
    static func epub2() -> Data {
        zip([
            ("META-INF/container.xml", container),
            ("OEBPS/one.html", chapter("One", paragraphs: 5)),
            ("OEBPS/two.html", chapter("Two", paragraphs: 5)),
            ("OEBPS/toc.ncx", """
            <?xml version="1.0"?>
            <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/"><navMap>
              <navPoint id="a"><navLabel><text>Part One</text></navLabel><content src="one.html"/>
                <navPoint id="b"><navLabel><text>Its second half</text></navLabel><content src="two.html#top"/></navPoint>
              </navPoint>
            </navMap></ncx>
            """),
            ("OEBPS/content.opf", """
            <?xml version="1.0"?>
            <opf:package xmlns:opf="http://www.idpf.org/2007/opf" xmlns:dc="http://purl.org/dc/elements/1.1/" version="2.0">
              <opf:metadata><dc:title>Old Style</dc:title></opf:metadata>
              <opf:manifest>
                <opf:item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
                <opf:item id="one" href="one.html" media-type="application/xhtml+xml"/>
                <opf:item id="two" href="two.html" media-type="application/xhtml+xml"/>
              </opf:manifest>
              <opf:spine toc="ncx"><opf:itemref idref="one"/><opf:itemref idref="two"/></opf:spine>
            </opf:package>
            """),
        ])
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
