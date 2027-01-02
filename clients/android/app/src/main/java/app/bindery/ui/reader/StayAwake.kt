package app.bindery.ui.reader

import android.view.View
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.delay
import kotlin.time.Duration.Companion.minutes

/** Longer than a page takes, even a full one on a large tablet. The Apple reader waits as long. */
internal val PATIENCE = 3.minutes

/**
 * Keeps the screen on while someone is reading, and only then.
 *
 * Reading a page touches nothing, so a reader has to hold off the screen timeout. Held for
 * as long as a book is open, though, a phone put down on a page stays lit until its battery
 * is gone. So the hold lasts for [PATIENCE] after each change of [reading] (the page, the
 * controls), and after coming back to the app; then the system's own timeout takes over.
 */
@Composable
internal fun StayAwake(view: View, wanted: Boolean, reading: Any?) {
    val owner = LocalLifecycleOwner.current
    LaunchedEffect(view, wanted, reading, owner) {
        if (!wanted) {
            view.keepScreenOn = false
            return@LaunchedEffect
        }
        owner.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            view.keepScreenOn = true
            try {
                delay(PATIENCE)
            } finally {
                // Leaving the app too: a view that goes to the background still holding can
                // let go later and not be heard, and the screen then stays on for good.
                view.keepScreenOn = false
            }
        }
    }
    DisposableEffect(view) { onDispose { view.keepScreenOn = false } }
}
