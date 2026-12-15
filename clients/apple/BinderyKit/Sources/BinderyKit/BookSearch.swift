import Foundation

// ---------------------------------------------------------------------- contents as a tree

/// A table-of-contents entry with the entries nested under it.
public struct TocNode: Sendable, Equatable, Identifiable {
    public let entry: TocEntry
    public var children: [TocNode]
    public var id: Int { entry.id }
    /// nil for a leaf, so a SwiftUI `OutlineGroup` draws no disclosure arrow for it.
    public var nested: [TocNode]? { children.isEmpty ? nil : children }
}

extension Epub {
    /// The contents as the book nests them. An entry deeper than the one before it is that
    /// one's child, however many levels it skips; a shallower one closes levels until it fits.
    public var tocTree: [TocNode] {
        var roots = [TocNode]()
        // The path of open nodes, as indices into each level's children.
        var path = [Int]()
        var depths = [Int]()

        func insert(_ node: TocNode, at path: ArraySlice<Int>, into nodes: inout [TocNode]) {
            guard let first = path.first else { nodes.append(node); return }
            insert(node, at: path.dropFirst(), into: &nodes[first].children)
        }
        func count(at path: ArraySlice<Int>, in nodes: [TocNode]) -> Int {
            guard let first = path.first else { return nodes.count }
            return count(at: path.dropFirst(), in: nodes[first].children)
        }

        for entry in toc {
            while let last = depths.last, last >= entry.depth {
                depths.removeLast()
                path.removeLast()
            }
            let index = count(at: path[...], in: roots)
            insert(TocNode(entry: entry, children: []), at: path[...], into: &roots)
            path.append(index)
            depths.append(entry.depth)
        }
        return roots
    }

    /// The entries that contain the one the reader is in, outermost first, to open them.
    public func tocAncestors(of id: Int) -> [Int] {
        guard toc.indices.contains(id) else { return [] }
        var out = [Int]()
        var depth = toc[id].depth
        for index in stride(from: id - 1, through: 0, by: -1) where toc[index].depth < depth {
            out.insert(index, at: 0)
            depth = toc[index].depth
        }
        return out
    }
}

// ---------------------------------------------------------------------- search

/// One place a search found, in the terms the reader can go to.
public struct SearchHit: Sendable, Equatable, Identifiable {
    public let spineIndex: Int
    /// Which match this is within its chapter, counting from 0, in reading order. The page
    /// finds the same one by counting the same way (reader.js `find`).
    public let occurrence: Int
    /// Roughly where in the chapter, for when the page cannot find it.
    public let progression: Double
    /// Text around the match, and where the match sits in it.
    public let snippet: String
    public let match: Range<String.Index>
    public var id: String { "\(spineIndex)/\(occurrence)" }
}

extension Epub {
    /// Every place `query` occurs, ignoring case, in reading order. Stops at `limit`.
    ///
    /// Reads every chapter, so call it off the main thread. Cancellation is checked between
    /// chapters.
    public func search(_ query: String, limit: Int = 500) -> [SearchHit] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard needle.count >= 2 else { return [] }
        var hits = [SearchHit]()

        for (index, item) in spine.enumerated() {
            if Task.isCancelled || hits.count >= limit { break }
            guard let resource = resource(item.href) else { continue }
            let text = ChapterText.plain(resource.data)
            guard !text.isEmpty else { continue }

            var from = text.startIndex
            var occurrence = 0
            while hits.count < limit, let found = text.range(of: needle, options: .caseInsensitive, range: from..<text.endIndex) {
                let offset = text.distance(from: text.startIndex, to: found.lowerBound)
                hits.append(Self.hit(in: text, found, spineIndex: index, occurrence: occurrence, progression: Double(offset) / Double(text.count)))
                occurrence += 1
                from = found.upperBound
            }
        }
        return hits
    }

    private static func hit(in text: String, _ found: Range<String.Index>, spineIndex: Int, occurrence: Int, progression: Double) -> SearchHit {
        let start = text.index(found.lowerBound, offsetBy: -48, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(found.upperBound, offsetBy: 90, limitedBy: text.endIndex) ?? text.endIndex
        // Start on a word, so the snippet does not open with half of one.
        var head = start
        if head != text.startIndex, let space = text[head..<found.lowerBound].firstIndex(where: \.isWhitespace) {
            head = text.index(after: space)
        }
        let prefix = (head == text.startIndex ? "" : "…") + text[head..<found.lowerBound]
        let suffix = text[found.upperBound..<end] + (end == text.endIndex ? "" : "…")
        let snippet = prefix + text[found] + suffix
        let lower = snippet.index(snippet.startIndex, offsetBy: prefix.count)
        let upper = snippet.index(lower, offsetBy: text[found].count)
        return SearchHit(spineIndex: spineIndex, occurrence: occurrence, progression: progression, snippet: snippet, match: lower..<upper)
    }
}

/// The words of a chapter, as a reader sees them: no markup, no head, no script or style,
/// entities decoded, runs of white space made one space.
enum ChapterText {
    static func plain(_ data: Data) -> String {
        let html = String(decoding: data, as: UTF8.self)
        var out = ""
        out.reserveCapacity(html.utf8.count / 2)
        var index = html.startIndex
        var skipping: String?   // inside <head>, <script> or <style>: everything until its end tag
        var bodySeen = !html.localizedCaseInsensitiveContains("<body")
        var space = true

        func emit(_ string: some StringProtocol) {
            for character in string {
                if character.isWhitespace {
                    if !space { out.append(" "); space = true }
                } else {
                    out.append(character)
                    space = false
                }
            }
        }

        while index < html.endIndex {
            if html[index] == "<" {
                guard let close = html[index...].firstIndex(of: ">") else { break }
                let tag = html[html.index(after: index)..<close]
                let name = tag.prefix { !$0.isWhitespace && $0 != "/" && $0 != ">" }.lowercased()
                let ending = tag.hasPrefix("/")
                let endName = ending ? tag.dropFirst().prefix { !$0.isWhitespace && $0 != ">" }.lowercased() : ""

                if let open = skipping {
                    if ending, endName == open { skipping = nil }
                } else if !ending, ["head", "script", "style"].contains(name), !tag.hasSuffix("/") {
                    skipping = name
                } else if name == "body" {
                    bodySeen = true
                } else if bodySeen, ["p", "div", "br", "li", "h1", "h2", "h3", "h4", "h5", "h6", "tr", "blockquote"].contains(ending ? endName : name) {
                    emit(" ")
                }
                index = html.index(after: close)
                continue
            }

            let next = html[index...].firstIndex(of: "<") ?? html.endIndex
            if skipping == nil, bodySeen { emit(decode(html[index..<next])) }
            index = next
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    private static let named: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
        "mdash": "—", "ndash": "–", "hellip": "…", "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”",
    ]

    /// The Latin-1 entities, in order from U+00A0: what an older EPUB writes accents with.
    private static let latin: [String: String] = Dictionary(uniqueKeysWithValues: """
        nbsp iexcl cent pound curren yen brvbar sect uml copy ordf laquo not shy reg macr deg plusmn sup2 sup3 acute micro para middot \
        cedil sup1 ordm raquo frac14 frac12 frac34 iquest Agrave Aacute Acirc Atilde Auml Aring AElig Ccedil Egrave Eacute Ecirc Euml \
        Igrave Iacute Icirc Iuml ETH Ntilde Ograve Oacute Ocirc Otilde Ouml times Oslash Ugrave Uacute Ucirc Uuml Yacute THORN szlig \
        agrave aacute acirc atilde auml aring aelig ccedil egrave eacute ecirc euml igrave iacute icirc iuml eth ntilde ograve oacute \
        ocirc otilde ouml divide oslash ugrave uacute ucirc uuml yacute thorn yuml
        """.split(separator: " ").enumerated().map { (String($1), String(Unicode.Scalar(UInt8(160 + $0)))) })

    static func decode(_ text: Substring) -> String {
        guard text.contains("&") else { return String(text) }
        var out = ""
        var index = text.startIndex
        while index < text.endIndex {
            if text[index] == "&", let semi = text[index...].prefix(12).firstIndex(of: ";") {
                let body = text[text.index(after: index)..<semi]
                var replacement: String?
                if body.hasPrefix("#x") || body.hasPrefix("#X") {
                    replacement = UInt32(body.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
                } else if body.hasPrefix("#") {
                    replacement = UInt32(body.dropFirst()).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
                } else {
                    replacement = named[String(body)] ?? latin[String(body)]
                }
                if let replacement {
                    out += replacement
                    index = text.index(after: semi)
                    continue
                }
            }
            out.append(text[index])
            index = text.index(after: index)
        }
        return out
    }
}
