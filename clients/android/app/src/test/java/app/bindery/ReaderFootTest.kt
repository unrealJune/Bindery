package app.bindery

import android.app.Application
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableDoubleStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.test.TouchInjectionScope
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipe
import androidx.compose.ui.unit.dp
import app.bindery.ui.reader.ReaderFoot
import app.bindery.ui.theme.BinderyTheme
import com.github.takahirom.roborazzi.captureRoboImage
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** A finger on the foot of the page: what it takes hold of, and where it ends up. */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [35], application = Application::class, qualifiers = "w411dp-h914dp-normal-long-notround-any-420dpi-keyshidden-nonav")
class ReaderFootTest {
    @get:Rule val compose = createComposeRule()

    private var total by mutableDoubleStateOf(0.89)
    private var returnTo by mutableStateOf<Double?>(null)
    private var taps = 0
    private var backs = 0
    private var starts = 0
    private val seen = mutableListOf<Double>()
    private var landed: Double? = null

    private fun foot(touch: TouchInjectionScope.() -> Unit) {
        compose.setContent {
            BinderyTheme(dark = false, dynamic = false) {
                Box(Modifier.fillMaxSize()) {
                    ReaderFoot(
                        total = total, page = 1, pages = 4, paged = true,
                        color = MaterialTheme.colorScheme.onSurface, link = MaterialTheme.colorScheme.primary, returnTo = returnTo,
                        chapterAt = { "Chapter ${(it * 10).toInt() + 1}" }, chapters = List(10) { it / 10.0 },
                        onTap = { taps++ }, onBack = { backs++ }, onScrubStart = { starts++ }, onScrub = { seen += it },
                        onScrubEnd = { landed = it }, onSeek = {},
                        modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = 16.dp),
                    )
                }
            }
        }
        compose.onNodeWithContentDescription("Position in the book").performTouchInput(touch)
        compose.waitForIdle()
    }

    @Test fun holdingThenSlidingReachesTheStartAndComesBack() {
        foot {
            down(center)
            advanceEventTime(400)
            moveTo(Offset(centerX - 1, centerY))
            moveTo(Offset(0f, centerY))
        }
        assertEquals(0.0, seen.last(), 0.0)
        compose.onNodeWithText("0%").assertExists()
        compose.onNodeWithText("Chapter 1").assertExists()
        compose.onRoot().captureRoboImage("build/screens/reader-scrub-light.png")
        compose.onNodeWithContentDescription("Position in the book").performTouchInput { moveTo(center); up() }
        compose.waitForIdle()
        assertEquals(0.89, landed!!, 0.0)
        assertEquals(0, taps)
    }

    @Test fun slidingTakesItWithoutWaiting() {
        foot { swipe(center, Offset(width.toFloat(), centerY), 200) }
        assertEquals(1, starts)
        assertEquals(1.0, landed!!, 0.0)
    }

    /** Jitter must not be a stream of places: each one put the preview off again. */
    @Test fun aRestingFingerAsksForNothing() {
        foot {
            down(center)
            advanceEventTime(400)
            repeat(40) { moveTo(Offset(centerX + if (it % 2 == 0) 2 else -2, centerY)) }
            up()
        }
        assertTrue(seen.isEmpty())
    }

    @Test fun aTapIsATap() {
        foot { down(center); advanceEventTime(60); up() }
        assertEquals(1, taps)
        assertEquals(0, starts)
    }

    @Test fun swipesUpAndPageTurnsAtTheSideAreNotSlides() {
        foot {
            swipe(center, Offset(centerX, centerY - 200), 150)
            swipe(Offset(width - 20f, centerY), Offset(centerX, centerY), 150)
        }
        assertEquals(0, starts)
        assertEquals(0, taps)
    }

    @Test fun theWayBackIsNotATapOnTheFoot() {
        returnTo = 0.18
        foot {}
        compose.onNodeWithText("Back to 18%", useUnmergedTree = true).performClick()
        compose.waitForIdle()
        assertEquals(1, backs)
        assertEquals(0, taps)
    }
}
