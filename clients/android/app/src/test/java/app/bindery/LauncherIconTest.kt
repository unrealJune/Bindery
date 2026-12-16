package app.bindery

import android.app.Application
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.drawable.AdaptiveIconDrawable
import android.graphics.drawable.Drawable
import com.github.takahirom.roborazzi.captureRoboImage
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/**
 * The launcher swaps in Android's stock icon when any layer fails to inflate, and the build
 * does not notice: an empty `pathData` compiles and then throws on the device.
 */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [35], application = Application::class)
class LauncherIconTest {
    private fun draw(drawable: Drawable): Bitmap = Bitmap.createBitmap(432, 432, Bitmap.Config.ARGB_8888).also {
        drawable.setBounds(0, 0, it.width, it.height)
        drawable.draw(Canvas(it))
    }

    @Test fun everyLayerInflatesAndDraws() {
        val icon = RuntimeEnvironment.getApplication().getDrawable(R.mipmap.ic_launcher) as AdaptiveIconDrawable
        draw(icon).captureRoboImage("build/screens/launcher-icon.png")
        for ((name, layer) in mapOf("background" to icon.background, "foreground" to icon.foreground, "monochrome" to icon.monochrome!!)) {
            val bitmap = draw(layer)
            val drawn = (0 until bitmap.height step 4).any { y -> (0 until bitmap.width step 4).any { x -> Color.alpha(bitmap.getPixel(x, y)) != 0 } }
            assertTrue("$name is blank", drawn)
        }
    }
}
