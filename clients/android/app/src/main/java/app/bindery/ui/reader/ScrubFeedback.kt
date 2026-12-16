package app.bindery.ui.reader

import android.os.Build
import android.os.SystemClock
import android.view.HapticFeedbackConstants
import android.view.View

/**
 * What the scrubber feels like: a firm catch when it is taken hold of, a light click at
 * every step, and a harder one at a chapter.
 *
 * Asked of the view rather than through Compose, whose tick is silent before Android 14.
 */
internal class ScrubFeedback(private val view: View) {
    private var last = 0L

    fun caught() {
        view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
        last = SystemClock.uptimeMillis()
    }

    fun moved(landmark: Boolean) {
        val now = SystemClock.uptimeMillis()
        // Steps closer than the motor can stop and start run together into a buzz.
        if (!landmark && now - last < 28) return
        last = now
        view.performHapticFeedback(
            when {
                landmark -> HapticFeedbackConstants.CONTEXT_CLICK
                Build.VERSION.SDK_INT >= 34 -> HapticFeedbackConstants.SEGMENT_TICK
                else -> HapticFeedbackConstants.CLOCK_TICK
            },
        )
    }
}
