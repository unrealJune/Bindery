package app.bindery.epub

import kotlinx.coroutines.ensureActive
import org.jsoup.Jsoup
import kotlin.coroutines.coroutineContext

/** A contents entry with the entries nested under it, as the book's own contents nest them. */
data class TocNode(val entry: TocEntry, val index: Int, val children: List<TocNode>)

/** The contents as a tree, from the depth each flat entry carries. */
val Epub.tocTree: List<TocNode>
    get() {
        // Each entry takes the run of deeper entries after it.
        fun build(from: Int, depth: Int): Pair<List<TocNode>, Int> {
            val out = mutableListOf<TocNode>()
            var i = from
            while (i < toc.size && toc[i].depth >= depth) {
                val (children, next) = build(i + 1, toc[i].depth + 1)
                out += TocNode(toc[i], i, children)
                i = next
            }
            return out to i
        }
        return build(0, toc.minOfOrNull { it.depth } ?: 0).first
    }

/** The indexes of the entries that contain `index`, outermost first, so they can be opened. */
fun Epub.tocAncestors(index: Int): List<Int> {
    if (index !in toc.indices) return emptyList()
    val out = mutableListOf<Int>()
    var depth = toc[index].depth
    for (i in index - 1 downTo 0) {
        if (toc[i].depth < depth) {
            out += i
            depth = toc[i].depth
        }
    }
    return out.reversed()
}

/** One match of a search: which chapter, which match in it, and some text around it. */
data class SearchHit(
    val spineIndex: Int,
    /** Which match in the chapter this is, from 0, counted as reader.js `find` counts. */
    val occurrence: Int,
    /** Where it falls in the chapter, as a fraction: where to go if `find` cannot place it. */
    val progression: Double,
    val snippet: String,
    /** The match within `snippet`. */
    val match: IntRange,
) {
    val id: String get() = "$spineIndex/$occurrence"
}

object ChapterText {
    /**
     * A chapter's words as the reader shows them: no markup, scripts or styles, entities
     * decoded, every run of white space one space. Blocks are separated by a space.
     */
    fun plain(html: String): String {
        val document = Jsoup.parse(html)
        document.select("script, style, head").remove()
        return document.body().text().replace(Regex("\\s+"), " ").trim()
    }
}

/**
 * Every place `query` appears in the book, in reading order, case ignored. Up to `limit`
 * hits; at least two characters. Checks for cancellation between chapters, so a search
 * that is typed over stops.
 */
suspend fun Epub.search(query: String, limit: Int = 500): List<SearchHit> {
    val needle = query.trim().replace(Regex("\\s+"), " ").lowercase()
    if (needle.length < 2) return emptyList()

    val hits = mutableListOf<SearchHit>()
    for ((index, item) in spine.withIndex()) {
        coroutineContext.ensureActive()
        if (item.mediaType != "application/xhtml+xml" && item.mediaType != "text/html") continue
        val html = open(item.href)?.stream?.use { String(it.readBytes(), Charsets.UTF_8) } ?: continue
        val text = ChapterText.plain(html)
        val lower = text.lowercase()

        var at = lower.indexOf(needle)
        var occurrence = 0
        while (at >= 0) {
            // About forty characters before and sixty after, cut at spaces.
            val from = if (at <= 40) 0 else text.lastIndexOf(' ', at - 40).let { if (it < 0) 0 else it + 1 }
            val to = (at + needle.length + 60).let { end -> if (end >= text.length) text.length else text.indexOf(' ', end).let { if (it < 0) text.length else it } }
            val lead = if (from > 0) "…" else ""
            val snippet = lead + text.substring(from, to) + (if (to < text.length) "…" else "")
            val offset = lead.length + at - from
            hits += SearchHit(
                spineIndex = index,
                occurrence = occurrence,
                progression = if (text.isEmpty()) 0.0 else at.toDouble() / text.length,
                snippet = snippet,
                match = offset until offset + needle.length,
            )
            if (hits.size >= limit) return hits
            occurrence++
            at = lower.indexOf(needle, at + needle.length)
        }
    }
    return hits
}
