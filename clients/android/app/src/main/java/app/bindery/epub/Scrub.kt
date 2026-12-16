package app.bindery.epub

import kotlin.math.abs

/**
 * One slide of the scrubber: where the finger is, as a place in the book.
 *
 * The finger starts where the foot is, in the middle of the page, whatever the book is at.
 * So the place it took hold is the place the reader was, the two ends of the track are the
 * two ends of the book, and it is even in between on each side: nothing jumps at the start,
 * and both ends are always in reach.
 *
 * It moves in steps, an even distance apart under the finger, with each chapter's start
 * among them. `Scrub.swift` is the same, for Apple.
 *
 * @param from where the reader is.
 * @param x where the finger took hold, in the same measure as [left], [right] and [pitch].
 * @param chapters where each chapter starts.
 * @param pitch how far apart the steps are under the finger.
 */
class Scrub(from: Double, x: Double, left: Double, right: Double, chapters: List<Double>, private val pitch: Double) {
    /** [landmark]: a chapter starts here, or the book does, or it ends. */
    data class Stop(val total: Double, val landmark: Boolean, val x: Double)
    enum class Step { STOP, LANDMARK }

    val stops: List<Stop>
    private var index: Int

    val total: Double get() = stops[index].total

    init {
        val start = from.coerceIn(0.0, 1.0)
        val low = minOf(left, x - 1)
        val high = maxOf(right, x + 1)

        fun place(total: Double) = when {
            total < start -> low + (x - low) * total / start
            start < 1 -> x + (high - x) * (total - start) / (1 - start)
            else -> x
        }
        fun total(place: Double) =
            if (place < x) start * (place - low) / (x - low) else start + (1 - start) * (place - x) / (high - x)

        // In order of who gives way: where it began, the ends, chapters, the steps between.
        val kept = mutableListOf(Stop(start, false, x))
        fun add(total: Double, landmark: Boolean, clear: Double) {
            val at = place(total)
            if (total != start && kept.all { abs(it.x - at) >= clear }) kept += Stop(total, landmark, at)
        }
        add(0.0, true, 0.0)
        add(1.0, true, 0.0)
        chapters.forEach { if (it > 0 && it < 1) add(it, true, pitch * 0.6) }
        if (start > 0) generateSequence(x - pitch) { it - pitch }.takeWhile { it > low }.forEach { add(total(it), false, pitch * 0.6) }
        if (start < 1) generateSequence(x + pitch) { it + pitch }.takeWhile { it < high }.forEach { add(total(it), false, pitch * 0.6) }

        stops = kept.sortedBy { it.x }
        index = stops.indexOfFirst { it.total == start }
    }

    /**
     * The finger is at [x]. Null while it is still on the same step; otherwise what it came
     * to, or passed on the way.
     */
    fun move(x: Double): Step? {
        val next = stops.indices.minBy { abs(stops[it].x - x) }
        // A little past halfway before it lets go, so a resting finger doesn't chatter.
        if (next == index || abs(stops[index].x - x) <= abs(stops[next].x - x) + pitch * 0.2) return null
        val passed = if (next > index) stops.subList(index + 1, next + 1) else stops.subList(next, index)
        index = next
        return if (passed.any { it.landmark }) Step.LANDMARK else Step.STOP
    }
}
