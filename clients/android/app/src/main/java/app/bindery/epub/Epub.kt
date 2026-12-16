package app.bindery.epub

import org.jsoup.Jsoup
import org.jsoup.nodes.Document
import org.jsoup.nodes.Element
import org.jsoup.parser.Parser
import java.io.Closeable
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.net.URLDecoder
import java.util.zip.ZipEntry
import java.util.zip.ZipFile

data class SpineItem(
    /** Path inside the EPUB. */
    val href: String,
    val mediaType: String,
    /** Where this item starts, as a fraction of the whole book. */
    val start: Double,
    /** How much of the book it is. */
    val weight: Double,
)

data class TocEntry(val title: String, val spineIndex: Int, val fragment: String?, val depth: Int)

class EpubResource(val mediaType: String, val length: Long, val stream: InputStream)

/**
 * An EPUB opened for reading: its spine, its table of contents, and its files.
 *
 * Deliberately free of Android types, so the parsing — the part that meets other people's
 * files — is tested on the JVM.
 */
class Epub private constructor(
    private val zip: ZipFile,
    val title: String?,
    val spine: List<SpineItem>,
    val toc: List<TocEntry>,
    private val mediaTypes: Map<String, String>,
) : Closeable {

    private val entries: Map<String, ZipEntry> = zip.entries().asSequence().associateBy { it.name }
    private val foldedEntries: Map<String, ZipEntry> by lazy { entries.mapKeys { it.key.lowercase() } }

    fun open(path: String): EpubResource? {
        val entry = entries[path] ?: foldedEntries[path.lowercase()] ?: return null
        if (entry.isDirectory) return null
        return EpubResource(mediaTypes[entry.name] ?: guessType(entry.name), entry.size, zip.getInputStream(entry))
    }

    fun spineIndexOf(path: String): Int = spine.indexOfFirst { it.href == path }
        .takeIf { it >= 0 } ?: spine.indexOfFirst { it.href.equals(path, ignoreCase = true) }

    /** The text of a spine item as [Passages] compares it: no markup, no white space. */
    fun squeezed(spineIndex: Int): String {
        val item = spine.getOrNull(spineIndex) ?: return ""
        // As XML when it says so: an HTML parser reads `<title/>` as a title that never ends.
        val parser = if (item.mediaType == "application/xhtml+xml") Parser.xmlParser() else Parser.htmlParser()
        val document = open(item.href)?.stream?.use { Jsoup.parse(it, null, "", parser) } ?: return ""
        document.select("script, style").remove()
        return Passages.squeeze((document.selectFirst("body") ?: document).wholeText())
    }

    /** Position in the whole book for a position within one spine item. */
    fun totalProgression(spineIndex: Int, progression: Double): Double {
        val item = spine.getOrNull(spineIndex) ?: return 0.0
        return (item.start + item.weight * progression.coerceIn(0.0, 1.0)).coerceIn(0.0, 1.0)
    }

    /** The inverse: which spine item a fraction of the book falls in, and how far into it. */
    fun locate(total: Double): Pair<Int, Double> {
        if (spine.isEmpty()) return 0 to 0.0
        val target = total.coerceIn(0.0, 1.0)
        val index = spine.indexOfLast { it.start <= target }.coerceAtLeast(0)
        val item = spine[index]
        val within = if (item.weight > 0) (target - item.start) / item.weight else 0.0
        return index to within.coerceIn(0.0, 1.0)
    }

    /**
     * A stored locator as a place in *this* file, in the order docs/CLIENT-API.md §4.1
     * gives: the path if the spine still has it, then the index, then the fraction. The
     * file may have changed since the locator was written — that is what a serial does.
     */
    fun resolve(href: String?, spineIndex: Int, progression: Double, total: Double, approximate: Boolean): Pair<Int, Double> {
        if (approximate) return locate(total)
        val byHref = href?.let(::spineIndexOf)?.takeIf { it >= 0 }
        if (byHref != null) return byHref to progression.coerceIn(0.0, 1.0)
        if (spineIndex in spine.indices) return spineIndex to progression.coerceIn(0.0, 1.0)
        return locate(total)
    }

    /** The entry a reader at this place is "in": the last one at or before it. */
    fun tocIndexAt(spineIndex: Int): Int = toc.indexOfLast { it.spineIndex <= spineIndex }

    fun chapterTitle(spineIndex: Int): String? = toc.getOrNull(tocIndexAt(spineIndex))?.title

    /**
     * Where each chapter starts, as a fraction of the book: the parts the contents name, or
     * every part when it names none.
     */
    val chapterStarts: List<Double> by lazy {
        spine.indices.filter { it == 0 || toc.isEmpty() || tocIndexAt(it) != tocIndexAt(it - 1) }.map { spine[it].start }
    }

    override fun close() = zip.close()

    companion object {
        @Throws(IOException::class)
        fun open(file: File): Epub {
            val zip = ZipFile(file)
            try {
                return read(zip)
            } catch (e: Exception) {
                zip.close()
                throw if (e is IOException) e else IOException("This EPUB could not be read: ${e.message}", e)
            }
        }

        private fun read(zip: ZipFile): Epub {
            val container = zip.xml("META-INF/container.xml") ?: throw IOException("Not an EPUB: no container.")
            val opfPath = container.local("rootfile").firstOrNull()?.attr("full-path")?.takeIf { it.isNotEmpty() }
                ?: throw IOException("Not an EPUB: no package document.")
            val opf = zip.xml(opfPath) ?: throw IOException("The EPUB's package document is missing.")
            val base = opfPath.substringBeforeLast('/', "")

            data class ManifestItem(val path: String, val mediaType: String, val properties: String)

            val manifest = opf.local("item").associate { item ->
                item.attr("id") to ManifestItem(
                    resolvePath(base, item.attr("href")), item.attr("media-type"), item.attr("properties"),
                )
            }

            val spineElement = opf.local("spine").firstOrNull()
            val paths = opf.local("itemref")
                .mapNotNull { manifest[it.attr("idref")] }
                .filter { zip.getEntry(it.path) != null }

            if (paths.isEmpty()) throw IOException("The EPUB has nothing to read in it.")

            // Uncompressed size stands in for length. It is not exact — markup is not prose —
            // but it is stable for a given file and the same on every platform, which is
            // what a shared position needs.
            val sizes = paths.map { zip.getEntry(it.path).size.coerceAtLeast(1).toDouble() }
            val total = sizes.sum()
            var running = 0.0
            val spine = paths.mapIndexed { index, item ->
                val start = running / total
                running += sizes[index]
                SpineItem(item.path, item.mediaType.ifEmpty { guessType(item.path) }, start, sizes[index] / total)
            }

            val indexByPath = spine.withIndex().associate { it.value.href to it.index }

            val nav = manifest.values.firstOrNull { "nav" in it.properties.split(' ') }
            val ncx = spineElement?.attr("toc")?.let(manifest::get)
                ?: manifest.values.firstOrNull { it.mediaType == "application/x-dtbncx+xml" }

            val toc = nav?.let { readNav(zip, it.path, indexByPath) }?.takeIf { it.isNotEmpty() }
                ?: ncx?.let { readNcx(zip, it.path, indexByPath) }
                ?: emptyList()

            val title = opf.local("title").firstOrNull()?.text()?.trim()?.takeIf { it.isNotEmpty() }

            return Epub(zip, title, spine, toc, manifest.values.associate { it.path to it.mediaType })
        }

        private fun readNav(zip: ZipFile, path: String, spine: Map<String, Int>): List<TocEntry> {
            val document = zip.getEntry(path)?.let { entry ->
                zip.getInputStream(entry).use { Jsoup.parse(it, "UTF-8", "") }
            } ?: return emptyList()

            val nav = document.select("nav").firstOrNull { "toc" in it.attr("epub:type") }
                ?: document.select("nav").firstOrNull()
                ?: return emptyList()

            val base = path.substringBeforeLast('/', "")
            val out = mutableListOf<TocEntry>()

            fun walk(list: Element, depth: Int) {
                for (item in list.children().filter { it.normalName() == "li" }) {
                    val link = item.children().firstOrNull { it.normalName() == "a" }
                    if (link != null) add(out, spine, base, link.attr("href"), link.text(), depth)
                    item.children().filter { it.normalName() == "ol" || it.normalName() == "ul" }.forEach { walk(it, depth + 1) }
                }
            }

            nav.children().filter { it.normalName() == "ol" || it.normalName() == "ul" }.forEach { walk(it, 0) }
            return out
        }

        private fun readNcx(zip: ZipFile, path: String, spine: Map<String, Int>): List<TocEntry> {
            val document = zip.xml(path) ?: return emptyList()
            val map = document.local("navMap").firstOrNull() ?: return emptyList()
            val base = path.substringBeforeLast('/', "")
            val out = mutableListOf<TocEntry>()

            fun walk(parent: Element, depth: Int) {
                for (point in parent.children().filter { it.localName() == "navPoint" }) {
                    val label = point.children().firstOrNull { it.localName() == "navLabel" }?.text().orEmpty()
                    val src = point.children().firstOrNull { it.localName() == "content" }?.attr("src").orEmpty()
                    add(out, spine, base, src, label, depth)
                    walk(point, depth + 1)
                }
            }

            walk(map, 0)
            return out
        }

        private fun add(out: MutableList<TocEntry>, spine: Map<String, Int>, base: String, href: String, title: String, depth: Int) {
            if (href.isBlank()) return
            val target = resolvePath(base, href.substringBefore('#'))
            val index = spine[target] ?: return
            val fragment = href.substringAfter('#', "").takeIf { it.isNotEmpty() }
            out += TocEntry(title.trim().ifEmpty { "Untitled" }, index, fragment, depth)
        }

        /** A manifest href against the directory of the file that mentions it. */
        fun resolvePath(base: String, href: String): String {
            val decoded = runCatching { URLDecoder.decode(href.substringBefore('#').replace("+", "%2B"), "UTF-8") }
                .getOrDefault(href.substringBefore('#'))
            val parts = ArrayDeque<String>()
            if (!decoded.startsWith("/")) base.split('/').filterTo(parts) { it.isNotEmpty() }

            for (part in decoded.split('/')) {
                when (part) {
                    "", "." -> Unit
                    ".." -> parts.removeLastOrNull()
                    else -> parts.addLast(part)
                }
            }
            return parts.joinToString("/")
        }

        fun guessType(path: String): String = when (path.substringAfterLast('.', "").lowercase()) {
            "xhtml", "xht" -> "application/xhtml+xml"
            "html", "htm" -> "text/html"
            "css" -> "text/css"
            "jpg", "jpeg" -> "image/jpeg"
            "png" -> "image/png"
            "gif" -> "image/gif"
            "webp" -> "image/webp"
            "svg" -> "image/svg+xml"
            "ttf" -> "font/ttf"
            "otf" -> "font/otf"
            "woff" -> "font/woff"
            "woff2" -> "font/woff2"
            "js" -> "text/javascript"
            "ncx", "opf", "xml" -> "application/xml"
            "mp3" -> "audio/mpeg"
            "mp4", "m4v" -> "video/mp4"
            else -> "application/octet-stream"
        }

        private fun ZipFile.xml(path: String): Document? = getEntry(path)?.let { entry ->
            getInputStream(entry).use { Jsoup.parse(it, "UTF-8", "", Parser.xmlParser()) }
        }

        /** Elements by name whatever prefix the file chose: `item`, `opf:item`, `dc:title`. */
        private fun Element.local(name: String): List<Element> = allElements.filter { it.localName() == name }

        private fun Element.localName(): String = tagName().substringAfter(':')
    }
}
