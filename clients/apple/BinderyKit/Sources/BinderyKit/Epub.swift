import Foundation

public struct SpineItem: Sendable, Equatable {
    /// Path inside the EPUB.
    public let href: String
    public let mediaType: String
    /// Where this item starts, as a fraction of the whole book.
    public let start: Double
    /// How much of the book it is.
    public let weight: Double
}

public struct TocEntry: Sendable, Equatable, Identifiable {
    public let id: Int
    public let title: String
    public let spineIndex: Int
    public let fragment: String?
    public let depth: Int
}

public struct EpubResource: Sendable {
    public let mediaType: String
    public let data: Data
}

public struct EpubError: LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
}

/// An EPUB opened for reading: its spine, its table of contents, and its files.
///
/// Free of anything to do with screens, so the parsing — the part that meets other
/// people's files — is tested from the command line.
public struct Epub: Sendable {
    private let zip: ZipArchive
    public let title: String?
    public let spine: [SpineItem]
    public let toc: [TocEntry]
    private let mediaTypes: [String: String]

    public func resource(_ path: String) -> EpubResource? {
        guard let entry = zip.entry(path), !entry.isDirectory, let data = try? zip.contents(of: entry) else { return nil }
        return EpubResource(mediaType: mediaTypes[entry.name].flatMap { $0.isEmpty ? nil : $0 } ?? Epub.guessType(entry.name), data: data)
    }

    public func spineIndex(of path: String) -> Int? {
        spine.firstIndex { $0.href == path } ?? spine.firstIndex { $0.href.lowercased() == path.lowercased() }
    }

    /// Position in the whole book for a position within one spine item.
    public func totalProgression(spineIndex: Int, progression: Double) -> Double {
        guard spine.indices.contains(spineIndex) else { return 0 }
        let item = spine[spineIndex]
        return clamp(item.start + item.weight * clamp(progression))
    }

    /// The inverse: which spine item a fraction of the book falls in, and how far into it.
    public func locate(_ total: Double) -> (spineIndex: Int, progression: Double) {
        guard !spine.isEmpty else { return (0, 0) }
        let target = clamp(total)
        let index = spine.lastIndex { $0.start <= target } ?? 0
        let item = spine[index]
        return (index, item.weight > 0 ? clamp((target - item.start) / item.weight) : 0)
    }

    /// A stored locator as a place in *this* file, in the order docs/CLIENT-API.md §4.1
    /// gives: the path if the spine still has it, then the index, then the fraction. The
    /// file may have changed since the locator was written — that is what a serial does.
    public func resolve(_ position: PositionRecord) -> (spineIndex: Int, progression: Double) {
        if position.approximate { return locate(position.totalProgression) }
        if let href = position.href, let index = spineIndex(of: href) { return (index, clamp(position.progression)) }
        if spine.indices.contains(position.spineIndex) { return (position.spineIndex, clamp(position.progression)) }
        return locate(position.totalProgression)
    }

    /// The entry a reader at this place is "in": the last one at or before it.
    public func tocIndex(at spineIndex: Int) -> Int? {
        toc.lastIndex { $0.spineIndex <= spineIndex }
    }

    public func chapterTitle(at spineIndex: Int) -> String? {
        tocIndex(at: spineIndex).map { toc[$0].title }
    }

    // ------------------------------------------------------------------ opening

    public static func open(_ url: URL) throws -> Epub {
        let zip: ZipArchive
        do { zip = try ZipArchive(url: url) } catch { throw EpubError(message: "This file isn't an EPUB.") }
        return try read(zip)
    }

    public static func open(data: Data) throws -> Epub {
        guard let zip = try? ZipArchive(data: data) else { throw EpubError(message: "This file isn't an EPUB.") }
        return try read(zip)
    }

    private struct ManifestItem { let path: String; let mediaType: String; let properties: String }

    private static func read(_ zip: ZipArchive) throws -> Epub {
        guard let container = xml(zip, "META-INF/container.xml") else { throw EpubError(message: "Not an EPUB: no container.") }
        guard let opfPath = container.all("rootfile").first?.attr("full-path"), !opfPath.isEmpty else {
            throw EpubError(message: "Not an EPUB: no package document.")
        }
        guard let opf = xml(zip, opfPath) else { throw EpubError(message: "The EPUB's package document is missing.") }
        let base = directory(of: opfPath)

        var manifest = [String: ManifestItem]()
        var manifestOrder = [ManifestItem]()
        for item in opf.all("item") {
            let entry = ManifestItem(path: resolvePath(base: base, href: item.attr("href")), mediaType: item.attr("media-type"), properties: item.attr("properties"))
            manifest[item.attr("id")] = entry
            manifestOrder.append(entry)
        }

        let spineElement = opf.all("spine").first
        let items = opf.all("itemref").compactMap { manifest[$0.attr("idref")] }.filter { zip.entry($0.path) != nil }
        guard !items.isEmpty else { throw EpubError(message: "The EPUB has nothing to read in it.") }

        // Uncompressed size stands in for length. It is not exact — markup is not prose —
        // but it is stable for a given file and the same on every platform, which is what
        // a shared position needs.
        let sizes = items.map { Double(max(1, zip.entry($0.path)?.size ?? 1)) }
        let total = sizes.reduce(0, +)
        var running = 0.0
        var spine = [SpineItem]()
        for (index, item) in items.enumerated() {
            spine.append(SpineItem(
                href: item.path, mediaType: item.mediaType.isEmpty ? guessType(item.path) : item.mediaType,
                start: running / total, weight: sizes[index] / total
            ))
            running += sizes[index]
        }

        var indexByPath = [String: Int]()
        for (index, item) in spine.enumerated() where indexByPath[item.href] == nil { indexByPath[item.href] = index }

        let nav = manifestOrder.first { $0.properties.split(separator: " ").contains("nav") }
        let ncx = (spineElement?.attr("toc")).flatMap { manifest[$0] }
            ?? manifestOrder.first { $0.mediaType == "application/x-dtbncx+xml" }

        var toc = nav.map { readNav(zip, $0.path, indexByPath) } ?? []
        if toc.isEmpty, let ncx { toc = readNcx(zip, ncx.path, indexByPath) }

        let title = opf.all("title").first?.text
        var types = [String: String]()
        for item in manifestOrder { types[item.path] = item.mediaType }

        return Epub(zip: zip, title: title?.isEmpty == false ? title : nil, spine: spine, toc: toc, mediaTypes: types)
    }

    private static func readNav(_ zip: ZipArchive, _ path: String, _ spine: [String: Int]) -> [TocEntry] {
        guard let document = xml(zip, path) else { return [] }
        let navs = document.all("nav")
        guard let nav = navs.first(where: { $0.attr("type").contains("toc") }) ?? navs.first else { return [] }

        let base = directory(of: path)
        var out = [TocEntry]()

        func lists(_ element: XMLElement) -> [XMLElement] {
            element.children(named: "ol") + element.children(named: "ul")
        }

        func walk(_ list: XMLElement, _ depth: Int) {
            for item in list.children(named: "li") {
                if let link = item.children(named: "a").first {
                    add(&out, spine, base, link.attr("href"), link.text, depth)
                }
                lists(item).forEach { walk($0, depth + 1) }
            }
        }

        lists(nav).forEach { walk($0, 0) }
        return out
    }

    private static func readNcx(_ zip: ZipArchive, _ path: String, _ spine: [String: Int]) -> [TocEntry] {
        guard let document = xml(zip, path), let map = document.all("navMap").first else { return [] }
        let base = directory(of: path)
        var out = [TocEntry]()

        func walk(_ parent: XMLElement, _ depth: Int) {
            for point in parent.children where point.localName == "navPoint" {
                let label = point.children.first { $0.localName == "navLabel" }?.text ?? ""
                let src = point.children.first { $0.localName == "content" }?.attr("src") ?? ""
                add(&out, spine, base, src, label, depth)
                walk(point, depth + 1)
            }
        }

        walk(map, 0)
        return out
    }

    private static func add(_ out: inout [TocEntry], _ spine: [String: Int], _ base: String, _ href: String, _ title: String, _ depth: Int) {
        guard !href.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let parts = href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard let index = spine[resolvePath(base: base, href: String(parts[0]))] else { return }
        let fragment = parts.count > 1 && !parts[1].isEmpty ? String(parts[1]).removingPercentEncoding ?? String(parts[1]) : nil
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        out.append(TocEntry(id: out.count, title: trimmed.isEmpty ? "Untitled" : trimmed, spineIndex: index, fragment: fragment, depth: depth))
    }

    private static func xml(_ zip: ZipArchive, _ path: String) -> XMLElement? {
        guard let entry = zip.entry(path), let data = try? zip.contents(of: entry) else { return nil }
        return XMLElement.parse(data)
    }

    static func directory(of path: String) -> String {
        path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
    }

    /// A manifest href against the directory of the file that mentions it.
    public static func resolvePath(base: String, href: String) -> String {
        let bare = href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let decoded = bare.removingPercentEncoding ?? bare
        var parts = decoded.hasPrefix("/") ? [] : base.split(separator: "/").map(String.init)

        for part in decoded.split(separator: "/") {
            switch part {
            case ".": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(String(part))
            }
        }
        return parts.joined(separator: "/")
    }

    public static func guessType(_ path: String) -> String {
        switch (path.split(separator: ".").last ?? "").lowercased() {
        case "xhtml", "xht": "application/xhtml+xml"
        case "html", "htm": "text/html"
        case "css": "text/css"
        case "jpg", "jpeg": "image/jpeg"
        case "png": "image/png"
        case "gif": "image/gif"
        case "webp": "image/webp"
        case "svg": "image/svg+xml"
        case "ttf": "font/ttf"
        case "otf": "font/otf"
        case "woff": "font/woff"
        case "woff2": "font/woff2"
        case "js": "text/javascript"
        case "ncx", "opf", "xml": "application/xml"
        case "mp3": "audio/mpeg"
        case "mp4", "m4v": "video/mp4"
        default: "application/octet-stream"
        }
    }
}

func clamp(_ value: Double) -> Double { min(1, max(0, value)) }
