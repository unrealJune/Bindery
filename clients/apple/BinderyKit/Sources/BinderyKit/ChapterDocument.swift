import Foundation

/// Preparing a chapter for the reader's web view.
public enum ChapterDocument {
    /// Adds the reader's viewport and stylesheet to a chapter, at the end of its head so
    /// they come after the book's own. Every tag is written to be valid as XML too:
    /// chapters are usually XHTML, and one unclosed tag there is a parse error, not a quirk.
    public static func inject(_ data: Data, stylesheet: String) -> Data {
        let injected = """
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no"/>\
        <link rel="stylesheet" type="text/css" href="\(stylesheet)"/>
        """

        let prolog = String(decoding: data.prefix(200), as: Unicode.ASCII.self)
        var encoding = String.Encoding.utf8
        if let match = prolog.firstMatch(of: /encoding\s*=\s*["']([A-Za-z0-9._-]+)["']/) {
            let cf = CFStringConvertIANACharSetNameToEncoding(String(match.1) as CFString)
            if cf != kCFStringEncodingInvalidId { encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf)) }
        }

        var html = String(data: data, encoding: encoding) ?? String(decoding: data, as: UTF8.self)
        if html.hasPrefix("\u{feff}") { html.removeFirst() }
        if encoding != .utf8 {
            html = html.replacing(/encoding\s*=\s*["'][A-Za-z0-9._-]+["']/, with: "encoding=\"utf-8\"", maxReplacements: 1)
        }

        if let close = html.firstMatch(of: /<\/head\s*>/.ignoresCase()) {
            html.replaceSubrange(close.range, with: injected + close.0)
        } else if let empty = html.firstMatch(of: /<head\s*\/>/.ignoresCase()) {
            html.replaceSubrange(empty.range, with: "<head>\(injected)</head>")
        } else if let open = html.firstMatch(of: /<html[^>]*>/.ignoresCase()) {
            html.replaceSubrange(open.range, with: open.0 + "<head>\(injected)</head>")
        } else {
            html = "<html><head>\(injected)</head><body>\(html)</body></html>"
        }

        return Data(html.utf8)
    }
}
