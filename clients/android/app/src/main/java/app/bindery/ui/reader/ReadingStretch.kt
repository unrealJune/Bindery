package app.bindery.ui.reader

import android.content.Context
import android.os.BatteryManager
import android.os.PowerManager
import android.os.Process
import android.provider.Settings
import app.bindery.data.DiagnosticEvent
import app.bindery.data.said
import app.bindery.data.toThousandths

/** The battery, 0–100, the charge left in it where the device counts that, and whether it is charging. */
data class Power(val percent: Int?, val microampHours: Int?, val charging: Boolean) {
    companion object {
        fun now(context: Context): Power? {
            val battery = context.getSystemService(BatteryManager::class.java) ?: return null
            return Power(
                // What a device does not know it answers with 0 or the smallest number there is.
                percent = battery.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY).takeIf { it in 1..100 },
                microampHours = battery.getIntProperty(BatteryManager.BATTERY_PROPERTY_CHARGE_COUNTER).takeIf { it > 0 },
                charging = battery.isCharging,
            )
        }
    }
}

/** One stretch of reading, from the book appearing to the screen leaving it, and what it cost. */
class ReadingStretch(private val began: Long, private val power: Power?, private val cpuMillis: Long) {
    private var touched = began
    private var turns = 0

    fun touch(at: Long, turned: Boolean = false) {
        touched = at
        if (turned) turns++
    }

    /** Null for a glance, which measures nothing. */
    fun ended(at: Long, end: Power?, cpuMillis: Long, vararg more: Pair<String, Any?>): DiagnosticEvent? {
        if (at - began < 10_000) return null
        val charging = if (power != null && end != null) power.charging || end.charging else null
        val used = if (charging == false && power?.microampHours != null && end?.microampHours != null) {
            (power.microampHours - end.microampHours) / 1000.0
        } else null
        return DiagnosticEvent(
            "reading", at,
            said(
                "seconds" to (at - began) / 1000,
                "turns" to turns,
                // How long the book lay open after the last touch: a screen lit for nobody.
                "idle_seconds" to ((at - touched) / 1000).coerceAtLeast(0),
                "battery_start" to power?.percent,
                "battery_end" to end?.percent,
                "battery_used_mah" to used?.toThousandths(),
                "charging" to charging,
                // This app's own; the page is drawn in a process of WebView's, which it can't see.
                "app_cpu_seconds" to ((cpuMillis - this.cpuMillis) / 1000.0).toThousandths(),
            ) + said(*more),
        )
    }

    companion object {
        fun begin(context: Context) = ReadingStretch(System.currentTimeMillis(), Power.now(context), Process.getElapsedCpuTime())

        /** The screen as it is set, 0–1, and whether the device is saving power. */
        fun surroundings(context: Context): Array<Pair<String, Any?>> = arrayOf(
            "brightness" to runCatching { Settings.System.getInt(context.contentResolver, Settings.System.SCREEN_BRIGHTNESS) }.getOrNull()
                ?.let { (it / 255.0).toThousandths() },
            "low_power" to context.getSystemService(PowerManager::class.java)?.isPowerSaveMode,
        )
    }
}
