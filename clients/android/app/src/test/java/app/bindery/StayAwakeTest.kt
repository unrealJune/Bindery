package app.bindery

import android.app.Application
import android.view.View
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.LifecycleRegistry
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.test.core.app.ApplicationProvider
import app.bindery.ui.reader.PATIENCE
import app.bindery.ui.reader.StayAwake
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import kotlin.time.Duration
import kotlin.time.Duration.Companion.seconds

/** The screen is held on while pages turn, and let go when they stop. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class)
class StayAwakeTest {
    @get:Rule val compose = createComposeRule()

    private val view = View(ApplicationProvider.getApplicationContext())
    private val app = object : LifecycleOwner {
        override val lifecycle = LifecycleRegistry.createUnsafe(this).apply { currentState = Lifecycle.State.RESUMED }
    }
    private var page by mutableIntStateOf(0)
    private var wanted by mutableStateOf(true)
    private var open by mutableStateOf(true)

    private fun start() {
        compose.mainClock.autoAdvance = false
        compose.setContent {
            CompositionLocalProvider(LocalLifecycleOwner provides app) { if (open) StayAwake(view, wanted, page) }
        }
        pass(1.seconds)
    }

    private fun pass(time: Duration) {
        compose.waitForIdle() // what was just changed is heard of first, then time passes
        compose.mainClock.advanceTimeBy(time.inWholeMilliseconds)
        compose.waitForIdle()
    }

    @Test fun `lets go when nobody is reading`() {
        start()
        assertTrue(view.keepScreenOn)
        pass(PATIENCE - 10.seconds)
        assertTrue(view.keepScreenOn)
        pass(20.seconds)
        assertFalse(view.keepScreenOn)
    }

    @Test fun `each page starts the wait again`() {
        start()
        repeat(3) {
            pass(PATIENCE - 10.seconds)
            assertTrue(view.keepScreenOn)
            page++
            pass(1.seconds)
        }
        pass(PATIENCE)
        assertFalse(view.keepScreenOn)
        page++
        pass(1.seconds)
        assertTrue(view.keepScreenOn)
    }

    @Test fun `not when it is switched off, nor once the book is closed`() {
        start()
        wanted = false
        pass(1.seconds)
        page++
        pass(1.seconds)
        assertFalse(view.keepScreenOn)
        wanted = true
        pass(1.seconds)
        assertTrue(view.keepScreenOn)
        open = false
        pass(1.seconds)
        assertFalse(view.keepScreenOn)
    }

    /** Left holding, the window went on holding after the view had let go. */
    @Test fun `lets go when the app is left, and takes hold on coming back`() {
        start()
        app.lifecycle.currentState = Lifecycle.State.CREATED
        pass(1.seconds)
        assertFalse(view.keepScreenOn)
        app.lifecycle.currentState = Lifecycle.State.RESUMED
        pass(1.seconds)
        assertTrue(view.keepScreenOn)
        pass(PATIENCE)
        assertFalse(view.keepScreenOn)
    }
}
