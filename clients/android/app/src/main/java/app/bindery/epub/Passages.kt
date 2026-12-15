package app.bindery.epub

/** What is needed of a highlight to find the chapter it is in. */
data class Passage(val id: String, val text: String, val href: String?, val spineIndex: Int, val progression: Double, val total: Double)

/**
 * Which chapter each highlight is in, in *this* file (docs/CLIENT-API.md §5.2).
 *
 * The file may have changed since a passage was marked, so the chapter its locator names is
 * checked for the words, and the others are searched if they are not there. Where in the
 * chapter is marks.js's business, which looks for the same words on the page.
 */
object Passages {
    private val IGNORED = Regex("[\\s\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000\u00AD\u200B\u200C\u200D\uFEFF]+")

    /** Below this many characters, finding the same words in another chapter means nothing. */
    private const val DISTINCT = 20

    fun squeeze(text: String): String = text.replace(IGNORED, "")

    /** The spine index of each passage by its id; null for one that is no longer in the book. */
    fun place(passages: List<Passage>, epub: Epub): Map<String, Int?> =
        place(passages, epub.spine.size, { epub.resolve(it.href, it.spineIndex, it.progression, it.total, false).first }, epub::squeezed)

    internal fun place(passages: List<Passage>, chapters: Int, expected: (Passage) -> Int, text: (Int) -> String): Map<String, Int?> {
        val placed = HashMap<String, Int?>()
        val missing = mutableListOf<Triple<Passage, String, Int>>()

        for ((index, here) in passages.groupBy(expected)) {
            val chapter = text(index)
            for (passage in here) {
                val words = squeeze(passage.text)
                if (words.isNotEmpty() && words in chapter) placed[passage.id] = index
                else {
                    placed[passage.id] = null
                    if (words.length >= DISTINCT) missing += Triple(passage, words, index)
                }
            }
        }

        // Every chapter is read once however many passages are lost, and the nearest wins.
        if (missing.isNotEmpty()) {
            for (index in 0 until chapters) {
                val chapter = text(index)
                for ((passage, words, from) in missing) {
                    if (index == from || words !in chapter) continue
                    val held = placed[passage.id]
                    if (held == null || kotlin.math.abs(index - from) < kotlin.math.abs(held - from)) placed[passage.id] = index
                }
            }
        }
        return placed
    }
}
