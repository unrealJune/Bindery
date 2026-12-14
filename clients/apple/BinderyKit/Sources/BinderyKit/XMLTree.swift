import Foundation

/// A parsed XML element. EPUB packaging is small and read once, so a tree is the simple
/// thing; names are matched without their prefix (`item`, `opf:item`, `dc:title`).
final class XMLElement {
    let name: String
    let attributes: [String: String]
    private(set) var children: [XMLElement] = []
    fileprivate var ownText = ""

    init(name: String, attributes: [String: String]) {
        self.name = name
        self.attributes = attributes
    }

    var localName: String { XMLElement.local(name) }

    /// An attribute by its name, with or without a prefix.
    func attr(_ key: String) -> String {
        attributes[key] ?? attributes.first { XMLElement.local($0.key) == key }?.value ?? ""
    }

    func children(named local: String) -> [XMLElement] {
        children.filter { $0.localName.lowercased() == local }
    }

    /// Every descendant with this local name, in document order.
    func all(_ local: String) -> [XMLElement] {
        var out = [XMLElement]()
        func walk(_ element: XMLElement) {
            for child in element.children {
                if child.localName == local { out.append(child) }
                walk(child)
            }
        }
        walk(self)
        return out
    }

    var text: String {
        var out = ownText
        for child in children { out += " " + child.text }
        return out.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func local(_ name: String) -> String {
        name.split(separator: ":").last.map(String.init) ?? name
    }

    static func parse(_ data: Data) -> XMLElement? {
        if let root = Builder.run(data) { return root }

        // XHTML leans on entities (`&nbsp;`) declared in a DTD that is not in the book, and
        // a strict parser stops at the first one. They are only spacing; give it another go.
        guard var string = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return nil }
        string = string.replacing(/&(?!amp;|lt;|gt;|quot;|apos;|#)[A-Za-z][A-Za-z0-9]*;/, with: " ")
        return Builder.run(Data(string.utf8))
    }

    private final class Builder: NSObject, XMLParserDelegate {
        var stack = [XMLElement]()
        var root: XMLElement?

        static func run(_ data: Data) -> XMLElement? {
            let parser = XMLParser(data: data)
            let builder = Builder()
            parser.delegate = builder
            parser.shouldResolveExternalEntities = false
            return parser.parse() ? builder.root : nil
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            let element = XMLElement(name: elementName, attributes: attributes)
            if let parent = stack.last { parent.children.append(element) } else { root = element }
            stack.append(element)
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
            stack.removeLast()
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            stack.last?.ownText += string
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            stack.last?.ownText += String(decoding: CDATABlock, as: UTF8.self)
        }
    }
}
