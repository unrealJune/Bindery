package app.bindery.data

import java.net.URLDecoder
import java.time.Instant

/**
 * A place handed over by another of the person's devices as a link — in practice a QR code
 * on an e-reader with no network (docs/CLIENT-API.md §4.6).
 */
data class Handoff(
    val bookId: String,
    val spineIndex: Int,
    val progression: Double,
    val totalProgression: Double,
    val readAt: Long,
    val from: String?,
) {
    /** The position this becomes here: this device's own reading, still to be pushed. */
    fun toRow() = PositionRow(
        bookId = bookId, href = null, spineIndex = spineIndex, progression = progression,
        totalProgression = totalProgression, readAt = readAt, dirty = true, deviceName = from,
    )

    companion object {
        /** Reads `bindery://position?…`, or null for anything that is not a whole, sane one. */
        fun parse(link: String?, now: Long = System.currentTimeMillis()): Handoff? {
            val query = link?.trim()?.takeIf { it.startsWith("bindery://position?") }?.substringAfter('?') ?: return null
            val values = query.split('&').mapNotNull { pair ->
                val key = pair.substringBefore('=', "").takeIf { it.isNotEmpty() } ?: return@mapNotNull null
                key to runCatching { URLDecoder.decode(pair.substringAfter('='), "UTF-8") }.getOrNull()
            }.toMap()

            val book = values["book"]?.takeIf { it.isNotBlank() && it.length <= 64 } ?: return null
            val spine = values["spine"]?.toIntOrNull()?.takeIf { it >= 0 } ?: return null
            val progression = values["p"]?.toDoubleOrNull()?.takeIf { it in 0.0..1.0 } ?: return null
            val total = values["t"]?.toDoubleOrNull()?.takeIf { it in 0.0..1.0 } ?: return null
            val at = values["at"]?.let { runCatching { Instant.parse(it).toEpochMilli() }.getOrNull() } ?: return null

            // A clock that is ahead must not make this place unbeatable.
            return Handoff(book, spine, progression, total, minOf(at, now), values["from"]?.takeIf { it.isNotBlank() }?.take(80))
        }
    }
}
