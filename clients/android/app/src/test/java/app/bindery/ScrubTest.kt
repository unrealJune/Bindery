package app.bindery

import app.bindery.epub.Scrub
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The same cases as ScrubTests.swift. */
class ScrubTest {
    private fun scrub(from: Double, chapters: List<Double> = emptyList()) = Scrub(from, 200.0, 30.0, 370.0, chapters, 7.0)

    @Test fun reachesBothEndsFromTheMiddle() {
        for (from in listOf(0.0, 0.02, 0.5, 0.89, 1.0)) {
            val scrub = scrub(from)
            assertEquals(from, scrub.total, 0.0)
            scrub.move(30.0)
            assertEquals(0.0, scrub.total, 0.0)
            scrub.move(370.0)
            assertEquals(1.0, scrub.total, 0.0)
            scrub.move(200.0)
            assertEquals(from, scrub.total, 0.0)
        }
    }

    @Test fun stepsAndDoesNotChatter() {
        val scrub = scrub(0.5)
        assertNull(scrub.move(203.0))
        assertEquals(Scrub.Step.STOP, scrub.move(206.0))
        val there = scrub.total
        assertTrue(there > 0.5)
        // Back over halfway by a hair: still there.
        assertNull(scrub.move(203.2))
        assertEquals(there, scrub.total, 0.0)
        assertEquals(Scrub.Step.STOP, scrub.move(200.0))
        assertEquals(0.5, scrub.total, 0.0)
    }

    @Test fun stopsExactlyOnChaptersAndFeelsTheOnesItPasses() {
        val scrub = scrub(0.5, listOf(0.0, 0.25, 0.75))
        assertEquals(Scrub.Step.LANDMARK, scrub.move(285.0))
        assertEquals(0.75, scrub.total, 0.0)
        assertEquals(Scrub.Step.STOP, scrub.move(300.0))
        assertEquals(Scrub.Step.LANDMARK, scrub.move(250.0))
    }

    @Test fun manyChaptersKeepTheirDistance() {
        val inner = scrub(0.3, List(400) { it / 400.0 }).stops.drop(1).dropLast(1)
        assertTrue(inner.zipWithNext().all { (a, b) -> b.x - a.x >= 4.1 })
    }
}
