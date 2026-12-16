package app.bindery.ui.reader

import android.annotation.SuppressLint
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.graphics.Rect
import android.view.ActionMode
import android.view.Menu
import android.view.MenuItem
import android.view.View
import android.view.ViewGroup
import android.webkit.JavascriptInterface
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import app.bindery.R
import app.bindery.epub.Epub
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import java.io.ByteArrayInputStream
import java.net.URLDecoder
import java.net.URLEncoder

interface ReaderEvents {
    fun onProgress(spineIndex: Int, progression: Double, page: Int, pages: Int, byReader: Boolean)
    /** The reader turned past the first (-1) or last (+1) page of the chapter. */
    fun onEdge(direction: Int)
    fun onTap()
    fun onInternalLink(spineIndex: Int, fragment: String?)
    fun onExternalLink(url: String)
    /** Text is being selected and the pages are laid out as a scroll for it, or are pages again. */
    fun onUnrolled(on: Boolean)
    /** The WebView's process went away and took the view with it: it needs a new controller. */
    fun onLost()
    /** A highlight was tapped. */
    fun onHighlight(id: String)
    /** "Highlight" or "Note" was chosen for the selected text. */
    fun onSelection(spineIndex: Int, selection: Selection, withNote: Boolean)
}

/** Selected text, as marks.js describes it: the start of a highlight. */
@Serializable
data class Selection(val text: String, val before: String? = null, val after: String? = null, val progression: Double = 0.0)

/** Called by name from reader.js; every method arrives on a WebView thread. */
class ReaderBridge(private val controller: ReaderController) {
    /** Which load the page talking now came from. One being replaced can still have things to say. */
    private var serial = 0

    @JavascriptInterface fun initial(): String {
        serial = controller.serial
        return controller.initial
    }
    @JavascriptInterface fun ready() = controller.postReady(serial)
    @JavascriptInterface fun tap() = controller.post { it.onTap() }
    @JavascriptInterface fun edge(direction: Int) = controller.post { it.onEdge(direction) }
    @JavascriptInterface fun unrolled(on: Boolean) = controller.post { it.onUnrolled(on) }
    @JavascriptInterface fun mark(id: String) = controller.post { it.onHighlight(id) }
    @JavascriptInterface fun link(url: String) = controller.postLink(url)

    @JavascriptInterface
    fun progress(progression: Double, page: Int, pages: Int, byReader: Boolean) =
        controller.postProgress(serial, progression, page, pages, byReader)
}

/**
 * The WebView that draws one chapter of an [Epub] at a time.
 *
 * The book is served to it from the zip under a made-up origin, and that origin is all it
 * can reach: no request leaves the device, and a content-security policy stops the book
 * running scripts of its own. A book is a document here, not an application.
 */
@SuppressLint("SetJavaScriptEnabled")
class ReaderController(context: Context, private val epub: Epub, private val events: ReaderEvents) {

    private val main = Handler(Looper.getMainLooper())
    private val assets = context.assets
    private var settings: JsonObject = JsonObject(emptyMap())
    private var destroyed = false
    private var marks: Map<Int, JsonArray> = emptyMap()
    /** What the chapter was loaded with, to catch highlights that arrived while it loaded. */
    private var loadedMarks: JsonArray? = null

    @Volatile var initial: String = "{}"
        private set

    /** Counts the chapters opened. */
    @Volatile var serial = 0
        private set

    var spineIndex: Int = -1
        private set

    val view: WebView = PageView(context).apply {
        // WebView reads its own layout params, not the size it is given: with anything but
        // MATCH_PARENT it lays the page out as if the viewport had no height, `100vh` is
        // zero, and a paginated chapter comes out one line to a page. Compose's AndroidView
        // does not set these, so they are set here.
        layoutParams = ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
        this.settings.javaScriptEnabled = true
        this.settings.allowFileAccess = false
        this.settings.allowContentAccess = false
        this.settings.setSupportZoom(false)
        this.settings.builtInZoomControls = false
        this.settings.mediaPlaybackRequiresUserGesture = true
        overScrollMode = View.OVER_SCROLL_NEVER
        isVerticalScrollBarEnabled = false
        isHorizontalScrollBarEnabled = false
        addJavascriptInterface(ReaderBridge(this@ReaderController), "BinderyHost")
        webViewClient = Client()
    }

    /** A search match to select when the chapter loading now is ready. */
    private var pendingFind: Find? = null

    /** The chapter is laid out and takes commands; before that they would be lost. */
    private var ready = false
    /** Where to be in the chapter loading now, when that changed after it was asked for. */
    private var pendingGoTo: Double? = null

    fun load(index: Int, progression: Double, anchor: String? = null, mark: String? = null, find: Find? = null) {
        val item = epub.spine.getOrNull(index) ?: return
        spineIndex = index
        events.onUnrolled(false)
        pendingFind = find
        ready = false
        pendingGoTo = null
        loadedMarks = marks[index]
        initial = buildJsonObject {
            put("settings", settings)
            put("progression", progression.coerceIn(0.0, 1.0))
            put("anchor", anchor)
            put("mark", mark)
            put("marks", marks[index] ?: NO_MARKS)
            put("hasPrevious", index > 0)
            put("hasNext", index < epub.spine.lastIndex)
        }.toString()

        serial++
        view.loadUrl(ORIGIN + BOOK + item.href.split('/').joinToString("/") { URLEncoder.encode(it, "UTF-8").replace("+", "%20") })
    }

    fun apply(settings: JsonObject, textZoom: Int, background: Int) {
        this.settings = settings
        view.setBackgroundColor(background)
        view.settings.textZoom = textZoom
        js("window.Bindery && Bindery.apply($settings)")
    }

    fun next() = js("window.Bindery && Bindery.next()")
    fun previous() = js("window.Bindery && Bindery.previous()")
    fun goTo(progression: Double) {
        if (!ready) pendingGoTo = progression
        else js("window.Bindery && Bindery.goTo(${progression.coerceIn(0.0, 1.0)})")
    }
    fun anchor(id: String) = js("window.Bindery && Bindery.anchor(${JsonPrimitive(id)})")

    /** To the page a highlight starts on, or to [fallback] when it is not in this chapter. */
    fun mark(id: String, fallback: Double) =
        js("window.Bindery && Bindery.mark(${JsonPrimitive(id)}, ${fallback.coerceIn(0.0, 1.0)})")

    /** The highlights of each chapter, as marks.js takes them. */
    fun setMarks(next: Map<Int, JsonArray>) {
        val changed = next[spineIndex] != marks[spineIndex]
        marks = next
        if (changed) js("window.Bindery && Bindery.marks(${next[spineIndex] ?: NO_MARKS})")
    }

    private fun takeSelection(withNote: Boolean, then: () -> Unit) {
        val index = spineIndex
        view.evaluateJavascript("window.Bindery ? Bindery.selection() : null") { result ->
            then()
            if (destroyed) return@evaluateJavascript
            val selection = runCatching { Json.decodeFromString<Selection?>(result) }.getOrNull() ?: return@evaluateJavascript
            js("window.Bindery && Bindery.deselect()")
            events.onSelection(index, selection, withNote)
        }
    }

    fun find(find: Find) =
        js("window.Bindery && Bindery.find(${JsonPrimitive(find.query)}, ${find.occurrence}, ${find.fallback.coerceIn(0.0, 1.0)})")

    private fun runPendingFind() {
        val find = pendingFind ?: return
        pendingFind = null
        find(find)
    }

    fun destroy() {
        destroyed = true
        main.removeCallbacksAndMessages(null)
        view.stopLoading()
        view.removeJavascriptInterface("BinderyHost")
        view.destroy()
    }

    private fun js(script: String) {
        if (!destroyed) view.evaluateJavascript(script, null)
    }

    internal fun post(block: (ReaderEvents) -> Unit) {
        main.post { if (!destroyed) block(events) }
    }

    internal fun postReady(from: Int) = post {
        if (from != serial) return@post
        val current = marks[spineIndex]
        if (current != loadedMarks) js("window.Bindery && Bindery.marks(${current ?: NO_MARKS})")
        ready = true
        pendingGoTo?.let { pendingGoTo = null; goTo(it) }
        runPendingFind()
    }

    internal fun postProgress(from: Int, progression: Double, page: Int, pages: Int, byReader: Boolean) {
        post { if (from == serial) it.onProgress(spineIndex, progression, page, pages, byReader) }
    }

    internal fun postLink(url: String) = post { events ->
        val path = bookPath(url)
        if (path == null) {
            if (url.startsWith("http://") || url.startsWith("https://")) events.onExternalLink(url)
            return@post
        }

        val index = epub.spineIndexOf(path)
        val fragment = url.substringAfter('#', "").takeIf { it.isNotEmpty() }?.let { URLDecoder.decode(it, "UTF-8") }

        when {
            index < 0 -> Unit
            index == spineIndex && fragment != null -> anchor(fragment)
            index == spineIndex -> goTo(0.0)
            else -> events.onInternalLink(index, fragment)
        }
    }

    /** The path inside the EPUB a reader-origin URL names, or null for anywhere else. */
    private fun bookPath(url: String): String? {
        if (!url.startsWith(ORIGIN + BOOK)) return null
        val encoded = url.removePrefix(ORIGIN + BOOK).substringBefore('#').substringBefore('?')
        return runCatching { URLDecoder.decode(encoded.replace("+", "%2B"), "UTF-8") }.getOrNull()
    }

    /** A WebView whose selection menu also offers to highlight. */
    private inner class PageView(context: Context) : WebView(context) {
        override fun startActionMode(callback: ActionMode.Callback, type: Int): ActionMode? =
            super.startActionMode(SelectionMenu(callback), type)
    }

    private inner class SelectionMenu(private val own: ActionMode.Callback) : ActionMode.Callback2() {
        override fun onCreateActionMode(mode: ActionMode, menu: Menu): Boolean = own.onCreateActionMode(mode, menu).also { offer(menu) }

        // WebView rebuilds its menu as the selection changes.
        override fun onPrepareActionMode(mode: ActionMode, menu: Menu): Boolean = own.onPrepareActionMode(mode, menu) or offer(menu)

        override fun onActionItemClicked(mode: ActionMode, item: MenuItem): Boolean {
            if (item.itemId != R.id.highlight && item.itemId != R.id.highlight_note) return own.onActionItemClicked(mode, item)
            takeSelection(withNote = item.itemId == R.id.highlight_note) { mode.finish() }
            return true
        }

        override fun onDestroyActionMode(mode: ActionMode) = own.onDestroyActionMode(mode)

        override fun onGetContentRect(mode: ActionMode, view: View, outRect: Rect) =
            if (own is ActionMode.Callback2) own.onGetContentRect(mode, view, outRect) else super.onGetContentRect(mode, view, outRect)

        private fun offer(menu: Menu): Boolean {
            if (menu.findItem(R.id.highlight) != null) return false
            menu.add(Menu.NONE, R.id.highlight, 0, "Highlight")
            menu.add(Menu.NONE, R.id.highlight_note, 0, "Add note")
            return true
        }
    }

    private inner class Client : WebViewClient() {
        /**
         * The system ends this process when memory is short, usually while the app is away.
         * Unless that is answered for here, it ends the app too.
         */
        override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
            if (!destroyed) events.onLost()
            return true
        }

        override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
            // Navigation is the app's: links are reported by the page script and decided here.
            val url = request.url.toString()
            if (bookPath(url) != null && request.isForMainFrame && !request.hasGesture()) return false
            postLink(url)
            return true
        }

        override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? {
            val url = request.url.toString()

            if (url.startsWith("data:") || url.startsWith("blob:") || url.startsWith("about:")) return null

            if (url.startsWith(ORIGIN + ASSETS)) {
                val name = url.removePrefix(ORIGIN + ASSETS).substringBefore('?')
                val type = if (name.endsWith(".css")) "text/css" else "text/javascript"
                return runCatching { WebResourceResponse(type, "utf-8", assets.open("reader/$name")) }.getOrElse { blocked() }
            }

            val path = bookPath(url) ?: return blocked()
            val resource = epub.open(path) ?: return notFound()

            if (resource.mediaType != "application/xhtml+xml" && resource.mediaType != "text/html") {
                return WebResourceResponse(resource.mediaType, null, resource.stream)
            }

            val bytes = resource.stream.use { inject(it.readBytes()) }
            return WebResourceResponse(resource.mediaType, "utf-8", 200, "OK", DOCUMENT_HEADERS, ByteArrayInputStream(bytes))
        }
    }

    companion object {
        private val NO_MARKS = JsonArray(emptyList())

        /** `.invalid` never resolves; nothing is ever actually sent anywhere. */
        const val ORIGIN = "https://reader.bindery.invalid"
        private const val BOOK = "/book/"
        private const val ASSETS = "/__bindery/"

        private val DOCUMENT_HEADERS = mapOf(
            "Content-Security-Policy" to
                "default-src 'self' data: blob:; script-src $ORIGIN$ASSETS; style-src 'self' 'unsafe-inline'; " +
                "connect-src 'none'; frame-src 'none'; object-src 'none'; form-action 'none'",
            "Cache-Control" to "no-store",
        )

        private const val INJECTED =
            """<meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no"/>""" +
                """<link rel="stylesheet" type="text/css" href="/__bindery/reader.css"/>""" +
                """<script type="text/javascript" src="/__bindery/marks.js"></script>""" +
                """<script type="text/javascript" src="/__bindery/reader.js"></script>"""

        private val HEAD_CLOSE = Regex("</head\\s*>", RegexOption.IGNORE_CASE)
        private val HEAD_EMPTY = Regex("<head\\s*/>", RegexOption.IGNORE_CASE)
        private val HTML_OPEN = Regex("<html[^>]*>", RegexOption.IGNORE_CASE)
        private val ENCODING = Regex("""encoding\s*=\s*["']([A-Za-z0-9._-]+)["']""")

        /**
         * Adds the reader's stylesheet and script to a chapter, at the end of its head so
         * they come after the book's own. Every tag is written to be valid as XML too:
         * chapters are usually XHTML, and one unclosed tag there is a parse error, not a quirk.
         */
        fun inject(bytes: ByteArray): ByteArray {
            val prolog = String(bytes, 0, minOf(bytes.size, 200), Charsets.ISO_8859_1)
            val charset = ENCODING.find(prolog)?.groupValues?.get(1)
                ?.let { runCatching { charset(it) }.getOrNull() } ?: Charsets.UTF_8

            var html = String(bytes, charset).removePrefix("﻿")
            if (charset != Charsets.UTF_8) html = ENCODING.replaceFirst(html, "encoding=\"utf-8\"")

            val close = HEAD_CLOSE.find(html)
            val empty = HEAD_EMPTY.find(html)
            val open = HTML_OPEN.find(html)

            val out = when {
                close != null -> html.replaceRange(close.range, INJECTED + close.value)
                empty != null -> html.replaceRange(empty.range, "<head>$INJECTED</head>")
                open != null -> html.replaceRange(open.range, open.value + "<head>$INJECTED</head>")
                else -> "<html><head>$INJECTED</head><body>$html</body></html>"
            }

            return out.toByteArray(Charsets.UTF_8)
        }

        private fun blocked() = WebResourceResponse("text/plain", "utf-8", 403, "Blocked", emptyMap(), ByteArrayInputStream(ByteArray(0)))
        private fun notFound() = WebResourceResponse("text/plain", "utf-8", 404, "Not Found", emptyMap(), ByteArrayInputStream(ByteArray(0)))
    }
}
