import BinderyKit
import OSLog
import SwiftUI
import WebKit

/// The web view that draws one chapter of an EPUB at a time.
///
/// The book is served to it from the zip under a made-up scheme, and that is all it can
/// reach: no request leaves the device, and a content-security policy allows the book no
/// script at all — the reader's own is injected by the app, outside the page's policy. A
/// book is a document here, not an application.
final class ReaderWeb: NSObject {
    static let scheme = "bindery-reader"
    static let origin = "bindery-reader://local"
    private static let bookPrefix = "/book/"
    private static let stylesheet = "/__bindery/reader.css"

    struct Events {
        var progress: (_ spineIndex: Int, _ progression: Double, _ page: Int, _ pages: Int, _ byReader: Bool) -> Void = { _, _, _, _, _ in }
        /// The reader turned past the first (-1) or last (+1) page of the chapter.
        var edge: (Int) -> Void = { _ in }
        var tap: () -> Void = {}
        var internalLink: (_ spineIndex: Int, _ fragment: String?) -> Void = { _, _ in }
        var externalLink: (URL) -> Void = { _ in }
        /// The chapter is laid out and placed; it can be shown.
        var ready: () -> Void = {}
        /// With the curl, the page asked to turn by one (a tap at the edge, a key).
        var turn: (Int) -> Void = { _ in }
        /// Text is being selected and the pages are laid out as a scroll for it, or are pages again.
        var unrolled: (Bool) -> Void = { _ in }
        /// The web engine's process went away, and the chapter with it.
        var lost: () -> Void = {}
        /// A highlight was tapped.
        var highlight: (_ id: String) -> Void = { _ in }
        /// "Highlight" or "Add Note" was chosen for the selected text.
        var selection: (_ spineIndex: Int, _ selection: Selection, _ withNote: Bool) -> Void = { _, _, _ in }
    }

    /// Selected text, as marks.js describes it: the start of a highlight.
    struct Selection: Decodable {
        var text: String
        var before: String?
        var after: String?
        var progression: Double
    }

    let webView: WKWebView
    var epub: Epub?
    var events = Events()
    private(set) var spineIndex = -1
    private var settings: [String: Any] = [:]
    private var paged = false
    /// The page is showing its pages as a scroll while text is selected.
    private var unrolled = false { didSet { if unrolled != oldValue { applyScrolling(); events.unrolled(unrolled) } } }
    /// The settings the chapter on screen was loaded with, to catch a change made while it loaded.
    private var loadedSettings = ""
    /// The highlights of each chapter, as marks.js takes them, in JSON.
    private var marks: [Int: String] = [:]
    private var loadedMarks = "[]"
    private let bridge = Bridge()
    private var painting: [Int: CheckedContinuation<Bool?, Never>] = [:]
    private var nextToken = 1

    private static let readerScript = resource("marks", "js") + "\n" + resource("reader", "js")
    private static let readerStyles = resource("reader", "css")

    private static func resource(_ name: String, _ ext: String) -> String {
        Bundle.main.url(forResource: name, withExtension: ext).flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
    }

    private static var warm: WKWebView?

    /// Starts the web engine's processes before a book is opened. Launching them is the
    /// slow part of showing a first page; a blank page pays for it ahead of time. It is let
    /// go once a chapter is up: kept, it is a whole process with nothing to show, and once
    /// anything has read the screen through accessibility it never rests.
    static func prewarm() {
        guard warm == nil else { return }
        let view = WKWebView(frame: .zero)
        view.loadHTMLString("", baseURL: nil)
        warm = view
    }

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(bridge, forURLScheme: Self.scheme)
        configuration.userContentController.add(bridge, name: "bindery")
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.preferredContentMode = .mobile
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        #if os(iOS)
        configuration.dataDetectorTypes = []
        #endif

        #if os(macOS)
        webView = TrackpadWebView(frame: .zero, configuration: configuration)
        #else
        webView = PageWebView(frame: .zero, configuration: configuration)
        #endif
        super.init()

        bridge.owner = self
        (webView as? Highlighting)?.highlight = { [weak self] in self?.takeSelection(withNote: $0) }
        webView.navigationDelegate = bridge
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        #if os(iOS)
        webView.isOpaque = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.showsHorizontalScrollIndicator = false
        webView.scrollView.alwaysBounceHorizontal = false
        #else
        webView.allowsMagnification = false
        #endif
    }

    /// The script-message handler keeps this alive through the web view; let go of it.
    func close() {
        webView.stopLoading()
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        webView.configuration.userContentController.removeAllUserScripts()
        events = Events()
        forgetPainting()
    }

    // ------------------------------------------------------------------ commands

    func load(_ index: Int, progression: Double, anchor: String? = nil, mark: String? = nil) {
        guard let epub, epub.spine.indices.contains(index) else { return }
        spineIndex = index
        unrolled = false
        loadedSettings = Self.json(settings)

        loadedMarks = marks[index] ?? "[]"
        let initial: [String: Any] = [
            "settings": settings, "progression": min(1, max(0, progression)), "anchor": anchor ?? NSNull(), "mark": mark ?? NSNull(),
            "marks": (try? JSONSerialization.jsonObject(with: Data(loadedMarks.utf8))) ?? [],
            "hasPrevious": index > 0, "hasNext": index < epub.spine.count - 1,
        ]
        // What reader.js calls `BinderyHost`: on Android a Java object, here a few
        // functions that post to the app.
        let shim = """
        window.BinderyHost = (function () {
          var post = function (m) { window.webkit.messageHandlers.bindery.postMessage(m); };
          window.addEventListener('error', function (e) { post({ t: 'error', m: String(e.message) + ' @' + e.lineno }); });
          var initial = \(Self.literal(Self.json(initial)));
          return {
            initial: function () { return initial; },
            ready: function () { post({ t: 'ready' }); },
            tap: function () { post({ t: 'tap' }); },
            edge: function (d) { post({ t: 'edge', d: d }); },
            mark: function (i) { post({ t: 'mark', i: i }); },
            turn: function (d) { post({ t: 'turn', d: d }); },
            unrolled: function (on) { post({ t: 'unrolled', on: on }); },
            painted: function (k, ok) { post({ t: 'painted', k: k, ok: ok !== false }); },
            link: function (u) { post({ t: 'link', u: u }); },
            progress: function (p, page, pages, by) { post({ t: 'progress', p: p, page: page, pages: pages, by: by }); }
          };
        })();
        """

        let scripts = webView.configuration.userContentController
        scripts.removeAllUserScripts()
        scripts.addUserScript(WKUserScript(source: shim, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        scripts.addUserScript(WKUserScript(source: Self.readerScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true))

        let path = epub.spine[index].href.split(separator: "/")
            .map { $0.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-._~"))) ?? String($0) }
            .joined(separator: "/")
        if let url = URL(string: Self.origin + Self.bookPrefix + path) {
            webView.load(URLRequest(url: url))
        }
    }

    /// - Parameter zoom: page zoom, which is how a Mac scales text; 1 on iOS.
    func apply(_ settings: [String: Any], zoom: Double, background: Color, paged: Bool) {
        self.settings = settings
        self.paged = paged
        #if os(iOS)
        let color = UIColor(background)
        webView.backgroundColor = color
        webView.scrollView.backgroundColor = color
        webView.underPageBackgroundColor = color
        #else
        webView.underPageBackgroundColor = NSColor(background)
        webView.pageZoom = zoom
        #endif
        applyScrolling()
        run("window.Bindery && Bindery.apply(\(Self.json(settings)))")
    }

    private func applyScrolling() {
        let pages = paged && !unrolled
        #if os(iOS)
        webView.scrollView.isScrollEnabled = !pages
        webView.scrollView.bounces = !pages
        #else
        (webView as? TrackpadWebView)?.paged = pages
        #endif
    }

    /// Shows a page of this chapter without moving the reader to it, and returns once it is
    /// drawn, for photographing it: true if it is there. The page refuses while a finger is on
    /// it, unless paper covers it. Whatever this returns, `unpeek` must follow.
    func peek(_ page: Int, covered: Bool) async -> Bool {
        await painted { "Bindery.peek(\(page), \(covered), \($0))" } ?? false
    }

    /// Puts the reader's own page back, and returns once it is drawn: true if the page
    /// peeked at was on show all along, false if it was not, nil if the page never answered.
    func unpeek() async -> Bool? {
        await painted { "Bindery.unpeek(\($0))" }
    }

    /// The reader is on this page now; returns once it is drawn: false if it never said so.
    @discardableResult
    func turnTo(_ page: Int) async -> Bool {
        await painted { "Bindery.turnTo(\(page), \($0))" } != nil
    }

    func find(_ query: String, occurrence: Int, fallback: Double) {
        run("window.Bindery && Bindery.find(\(Self.literal(query)), \(occurrence), \(min(1, max(0, fallback))))")
    }

    /// To the page a highlight starts on, or to `fallback` when it is not in this chapter.
    func mark(_ id: String, fallback: Double) {
        run("window.Bindery && Bindery.mark(\(Self.literal(id)), \(min(1, max(0, fallback))))")
    }

    /// Returns whether the chapter on screen is drawn differently for it.
    @discardableResult
    func setMarks(_ highlights: [PlacedHighlight]) -> Bool {
        let next = Dictionary(grouping: highlights.filter { $0.spineIndex != nil }, by: { $0.spineIndex! }).mapValues { here in
            let list: [[String: Any]] = here.map { placed in
                let record = placed.record
                return [
                    "id": record.id, "text": record.text, "before": record.before ?? "", "after": record.after ?? "",
                    "progression": record.progression, "color": record.color, "note": record.note != nil,
                ]
            }
            return (try? JSONSerialization.data(withJSONObject: list, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        }
        let changed = next[spineIndex] != marks[spineIndex]
        marks = next
        if changed { sendMarks() }
        return changed
    }

    private func sendMarks() {
        run("window.Bindery && Bindery.marks(JSON.parse(\(Self.literal(marks[spineIndex] ?? "[]"))))")
    }

    /// Takes what is selected as the start of a highlight, and lets go of the selection.
    func takeSelection(withNote: Bool) {
        let index = spineIndex
        webView.evaluateJavaScript("window.Bindery ? JSON.stringify(Bindery.selection()) : 'null'") { [weak self] result, _ in
            guard let self, let json = result as? String, let selection = try? JSONDecoder().decode(Selection.self, from: Data(json.utf8)) else { return }
            run("window.Bindery && Bindery.deselect()")
            events.selection(index, selection, withNote)
        }
    }

    /// Runs a command that answers with `painted(token)`, and waits for that — or for a
    /// moment, if the page never answers (it is between chapters, say): nil then.
    @discardableResult
    private func painted(_ command: (Int) -> String) async -> Bool? {
        let token = nextToken
        nextToken += 1
        return await withCheckedContinuation { continuation in
            painting[token] = continuation
            run("window.Bindery ? \(command(token)) : window.webkit.messageHandlers.bindery.postMessage({ t: 'painted', k: \(token), ok: false })")
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                self?.painting.removeValue(forKey: token)?.resume(returning: nil)
            }
        }
    }

    #if os(iOS)
    /// What the web view shows right now.
    func snapshot() async -> UIImage? {
        try? await webView.takeSnapshot(configuration: nil)
    }
    #endif

    /// Changes whenever a page would be laid out differently. Which way pages turn is not
    /// part of that: a page that curls is the page that slides.
    var layoutSignature: String { Self.json(settings.filter { $0.key != "curl" }) }

    /// Changes whenever a chapter's highlights would be drawn differently.
    func marksKey(_ index: Int) -> String { marks[index] ?? "[]" }

    #if os(iOS)
    /// Opens a chapter as `other` would show it, and returns a photograph of the page there.
    /// Nil if it did not open in good time.
    func photograph(_ index: Int, progression: Double, like other: ReaderWeb?) async -> UIImage? {
        guard let other else { return nil }
        epub = other.epub
        settings = other.settings
        marks = other.marks
        webView.backgroundColor = other.webView.backgroundColor
        webView.scrollView.backgroundColor = other.webView.backgroundColor
        webView.scrollView.isScrollEnabled = false
        webView.underPageBackgroundColor = other.webView.backgroundColor

        var opened = false
        events.ready = { opened = true }
        load(index, progression: progression)
        for _ in 0..<150 where !opened { try? await Task.sleep(for: .milliseconds(20)) }
        events.ready = {}
        guard opened else { return nil }
        await drawn()
        return await snapshot()
    }
    #endif

    /// Returns once what the page shows now has been drawn.
    func drawn() async {
        await painted { "requestAnimationFrame(function () { requestAnimationFrame(function () { BinderyHost.painted(\($0)); }); })" }
    }

    /// Whether the chapter is there and answering. A web view whose process is gone, or
    /// stuck, does not answer at all, so silence counts as no.
    func answers() async -> Bool {
        await withCheckedContinuation { continuation in
            var asked: CheckedContinuation<Bool, Never>? = continuation
            func say(_ yes: Bool) {
                asked?.resume(returning: yes)
                asked = nil
            }
            webView.evaluateJavaScript("!!(window.Bindery && document.documentElement.classList.contains('b-ready'))") { result, _ in
                say((result as? Bool) ?? false)
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                say(false)
            }
        }
    }

    func next() { run("window.Bindery && Bindery.next()") }
    func previous() { run("window.Bindery && Bindery.previous()") }
    func goTo(_ progression: Double) { run("window.Bindery && Bindery.goTo(\(min(1, max(0, progression))))") }
    func anchor(_ id: String) { run("window.Bindery && Bindery.anchor(\(Self.literal(id)))") }

    private func run(_ script: String) {
        webView.evaluateJavaScript(script + "; void 0", completionHandler: nil)
    }

    /// Keys in order, so the same settings always read the same: these are compared.
    private static func json(_ value: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: value, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// A string as a JavaScript string literal.
    private static func literal(_ string: String) -> String {
        let encoded = (try? JSONEncoder().encode(string)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
        return encoded.replacing("\u{2028}", with: "\\u2028").replacing("\u{2029}", with: "\\u2029")
    }

    // ------------------------------------------------------------------ from the page

    /// The path inside the EPUB a reader-origin URL names, or nil for anywhere else.
    private static func bookPath(_ url: URL) -> String? {
        guard url.scheme == scheme, url.host() == "local" else { return nil }
        let path = url.path(percentEncoded: false)
        return path.hasPrefix(bookPrefix) ? String(path.dropFirst(bookPrefix.count)) : nil
    }

    fileprivate func message(_ body: [String: Any]) {
        switch body["t"] as? String {
        case "ready":
            let current = Self.json(settings)
            if current != loadedSettings {
                loadedSettings = current
                run("window.Bindery && Bindery.apply(\(current))")
            }
            Self.warm = nil
            // Highlights that arrived while the chapter loaded.
            if (marks[spineIndex] ?? "[]") != loadedMarks { sendMarks() }
            events.ready()
        case "mark": (body["i"] as? String).map(events.highlight)
        case "error": Logger(subsystem: "com.unrealjune.bindery", category: "reader").error("reader.js: \((body["m"] as? String) ?? "", privacy: .public)")
        case "tap": events.tap()
        case "turn": events.turn((body["d"] as? Int) ?? 0)
        case "painted": (body["k"] as? Int).flatMap { painting.removeValue(forKey: $0) }?.resume(returning: (body["ok"] as? Bool) ?? true)
        case "unrolled": unrolled = (body["on"] as? Bool) ?? false
        case "edge": events.edge((body["d"] as? Int) ?? 0)
        case "link": (body["u"] as? String).flatMap(URL.init(string:)).map(link)
        case "progress":
            events.progress(spineIndex, (body["p"] as? Double) ?? 0, (body["page"] as? Int) ?? 0, (body["pages"] as? Int) ?? 1, (body["by"] as? Bool) ?? false)
        default: break
        }
    }

    /// Nobody will answer these now.
    private func forgetPainting() {
        painting.values.forEach { $0.resume(returning: nil) }
        painting = [:]
    }

    fileprivate func terminated() {
        forgetPainting()
        unrolled = false
        events.lost()
    }

    fileprivate func link(_ url: URL) {
        guard let path = Self.bookPath(url) else {
            if url.scheme == "http" || url.scheme == "https" { events.externalLink(url) }
            return
        }
        guard let index = epub?.spineIndex(of: path) else { return }
        let fragment = url.fragment(percentEncoded: false).flatMap { $0.isEmpty ? nil : $0 }

        if index != spineIndex {
            events.internalLink(index, fragment)
        } else if let fragment {
            anchor(fragment)
        } else {
            goTo(0)
        }
    }

    fileprivate func response(for url: URL) -> (HTTPURLResponse, Data)? {
        func reply(_ status: Int, _ type: String, _ data: Data, document: Bool = false) -> (HTTPURLResponse, Data)? {
            var headers = ["Content-Type": type, "Content-Length": String(data.count), "Cache-Control": "no-store"]
            if document {
                headers["Content-Security-Policy"] = "default-src 'self' \(Self.scheme): data: blob:; script-src 'none'; "
                    + "style-src 'self' \(Self.scheme): 'unsafe-inline'; connect-src 'none'; frame-src 'none'; object-src 'none'; form-action 'none'"
            }
            return HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers).map { ($0, data) }
        }

        guard url.host() == "local" else { return reply(403, "text/plain", Data()) }
        if url.path(percentEncoded: false) == Self.stylesheet {
            return reply(200, "text/css; charset=utf-8", Data(Self.readerStyles.utf8))
        }
        guard let path = Self.bookPath(url), let resource = epub?.resource(path) else { return reply(404, "text/plain", Data()) }

        if resource.mediaType == "application/xhtml+xml" || resource.mediaType == "text/html" {
            let body = ChapterDocument.inject(resource.data, stylesheet: Self.stylesheet)
            return reply(200, resource.mediaType + "; charset=utf-8", body, document: true)
        }
        return reply(200, resource.mediaType, resource.data)
    }

    /// The web view's delegates, kept apart so the web view does not own the reader.
    fileprivate final class Bridge: NSObject, WKURLSchemeHandler, WKScriptMessageHandler, WKNavigationDelegate {
        weak var owner: ReaderWeb?

        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            guard let url = task.request.url, let (response, data) = owner?.response(for: url) else {
                task.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            task.didReceive(response)
            task.didReceive(data)
            task.didFinish()
        }

        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else { return }
            owner?.message(body)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .cancel }
            // Navigation is the app's: only the chapters it loads itself go through. A link
            // the page script did not catch is reported, never followed.
            if action.targetFrame?.isMainFrame == true, ReaderWeb.bookPath(url) != nil, action.navigationType == .other {
                return .allow
            }
            if action.navigationType == .linkActivated { owner?.link(url) }
            return .cancel
        }

        /// The system ends this process when the app has been away a while and memory is
        /// short. What is left is an empty view that shows nothing and hears no touch.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            owner?.terminated()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // If the page script never reports in, show the chapter anyway rather than nothing.
            Task { [weak owner] in
                try? await Task.sleep(for: .milliseconds(700))
                owner?.events.ready()
            }
        }
    }
}

#if os(macOS)
struct ReaderWebView: NSViewRepresentable {
    let web: ReaderWeb
    func makeNSView(context: Context) -> WKWebView { web.webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
#endif

/// A web view whose menu over selected text also offers to highlight it.
private protocol Highlighting: AnyObject { var highlight: (_ withNote: Bool) -> Void { get set } }

#if os(iOS)
private final class PageWebView: WKWebView, Highlighting {
    var highlight: (Bool) -> Void = { _ in }

    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .context else { return }
        let menu = UIMenu(options: .displayInline, children: [
            UIAction(title: "Highlight", image: UIImage(systemName: "highlighter")) { [weak self] _ in self?.highlight(false) },
            UIAction(title: "Add Note", image: UIImage(systemName: "note.text.badge.plus")) { [weak self] _ in self?.highlight(true) },
        ])
        builder.insertSibling(menu, beforeMenu: .standardEdit)
    }
}
#endif

#if os(macOS)
/// A two-finger swipe on the trackpad moves the page with the fingers, and lifting them
/// finishes the turn or lets the page fall back, as a finger does on a phone.
///
/// The page's own wheel events cannot do this: they do not say when the fingers lift, and
/// the momentum that follows looks the same as the swipe. AppKit's events do, so the swipe
/// is followed here and the page is told where to be.
private final class TrackpadWebView: WKWebView, Highlighting {
    var paged = false
    var highlight: (Bool) -> Void = { _ in }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        // WebKit offers to copy exactly when something is selected.
        guard menu.items.contains(where: { $0.identifier?.rawValue == "WKMenuItemIdentifierCopy" }) else { return }
        let mark = NSMenuItem(title: "Highlight", action: #selector(markSelection), keyEquivalent: "")
        let note = NSMenuItem(title: "Add Note", action: #selector(noteSelection), keyEquivalent: "")
        for (index, item) in [mark, note, .separator()].enumerated() {
            if !item.isSeparatorItem { item.target = self }
            menu.insertItem(item, at: index)
        }
    }

    @objc private func markSelection() { highlight(false) }
    @objc private func noteSelection() { highlight(true) }

    private enum Gesture { case none, undecided, turning, passing, spent }
    private var gesture = Gesture.none
    private var dx = 0.0
    private var dy = 0.0
    private var recent: [(at: TimeInterval, dx: Double)] = []
    private var sending = false
    private var waiting: Double?

    override func scrollWheel(with event: NSEvent) {
        // A mouse wheel has no phases; the page turns one page per notch by itself.
        guard paged, !(event.phase.isEmpty && event.momentumPhase.isEmpty) else {
            gesture = .none
            return super.scrollWheel(with: event)
        }

        if event.phase.contains(.began) || event.phase.contains(.mayBegin) {
            if gesture == .turning { finish(cancelled: true) }
            gesture = .undecided
            dx = 0
            dy = 0
            recent = []
        }

        switch gesture {
        case .none, .passing:
            super.scrollWheel(with: event)
        case .spent:
            break // the momentum after a turn: the turn already happened
        case .undecided, .turning:
            guard event.momentumPhase.isEmpty else { return }
            dx += event.scrollingDeltaX
            dy += event.scrollingDeltaY
            recent.append((event.timestamp, event.scrollingDeltaX))
            recent.removeAll { event.timestamp - $0.at > 0.08 }

            if gesture == .undecided, abs(dx) + abs(dy) > 4 {
                // An up-and-down swipe stays what it was: one page per swipe.
                gesture = abs(dx) >= abs(dy) ? .turning : .passing
                if gesture == .passing { return super.scrollWheel(with: event) }
            }
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                if gesture == .turning { finish(cancelled: event.phase.contains(.cancelled)) }
                gesture = gesture == .turning ? .spent : .none
            } else if gesture == .turning {
                drag(to: dx)
            }
        }
    }

    /// The page works in its own pixels, which page zoom makes larger than points.
    private var scale: Double { max(0.1, pageZoom) }

    private func drag(to x: Double) {
        guard !sending else { waiting = x; return }
        sending = true
        evaluateJavaScript("window.Bindery && Bindery.drag(\(x / scale))") { [weak self] _, _ in
            guard let self else { return }
            sending = false
            if let next = waiting {
                waiting = nil
                drag(to: next)
            }
        }
    }

    private func finish(cancelled: Bool) {
        waiting = nil
        // A flick: the fingers were still moving when they lifted.
        let span = (recent.last?.at ?? 0) - (recent.first?.at ?? 0)
        let speed = span > 0 ? abs(recent.reduce(0) { $0 + $1.dx }) / (span * 1000) : 0
        let x = cancelled ? 0 : dx / scale
        evaluateJavaScript("window.Bindery && Bindery.release(\(x), \(!cancelled && speed > 0.4))", completionHandler: nil)
    }
}
#endif
