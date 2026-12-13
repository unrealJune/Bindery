package app.bindery.ui.theme

import android.os.Build
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.MaterialExpressiveTheme
import androidx.compose.material3.MotionScheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.material3.Typography
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.sp
import app.bindery.data.ReaderTheme

// Used where the wallpaper cannot supply a palette (before Android 12): leather and paper.
private val FallbackLight = lightColorScheme(
    primary = Color(0xFF8A4B14),
    onPrimary = Color.White,
    primaryContainer = Color(0xFFFFDCC2),
    onPrimaryContainer = Color(0xFF2E1500),
    secondary = Color(0xFF745944),
    secondaryContainer = Color(0xFFFFDCC2),
    onSecondaryContainer = Color(0xFF2A1707),
    tertiary = Color(0xFF5C6237),
    tertiaryContainer = Color(0xFFE1E7B1),
    onTertiaryContainer = Color(0xFF191E00),
    background = Color(0xFFFFF8F4),
    surface = Color(0xFFFFF8F4),
    onSurface = Color(0xFF201A16),
    surfaceVariant = Color(0xFFF3DFD1),
    onSurfaceVariant = Color(0xFF51443A),
    surfaceContainer = Color(0xFFF8ECE3),
    surfaceContainerHigh = Color(0xFFF2E6DD),
    surfaceContainerHighest = Color(0xFFECE0D7),
    surfaceContainerLow = Color(0xFFFEF1E8),
    surfaceContainerLowest = Color(0xFFFFFFFF),
    surfaceBright = Color(0xFFFFF8F4),
    surfaceDim = Color(0xFFE4D8CF),
    onSecondary = Color.White,
    onTertiary = Color.White,
    onBackground = Color(0xFF201A16),
    outline = Color(0xFF837469),
    outlineVariant = Color(0xFFD6C3B5),
    inverseSurface = Color(0xFF362F2A),
    inverseOnSurface = Color(0xFFFBEEE5),
    inversePrimary = Color(0xFFFFB77C),
    surfaceTint = Color(0xFF8A4B14),
)

private val FallbackDark = darkColorScheme(
    primary = Color(0xFFFFB77C),
    onPrimary = Color(0xFF4C2700),
    primaryContainer = Color(0xFF6C3A05),
    onPrimaryContainer = Color(0xFFFFDCC2),
    secondary = Color(0xFFE3C0A6),
    secondaryContainer = Color(0xFF5A422E),
    onSecondaryContainer = Color(0xFFFFDCC2),
    tertiary = Color(0xFFC5CB97),
    tertiaryContainer = Color(0xFF444A22),
    onTertiaryContainer = Color(0xFFE1E7B1),
    background = Color(0xFF18120E),
    surface = Color(0xFF18120E),
    onSurface = Color(0xFFECE0D7),
    surfaceVariant = Color(0xFF51443A),
    onSurfaceVariant = Color(0xFFD6C3B5),
    surfaceContainer = Color(0xFF251E19),
    surfaceContainerHigh = Color(0xFF302823),
    surfaceContainerHighest = Color(0xFF3B332D),
    surfaceContainerLow = Color(0xFF201A16),
    surfaceContainerLowest = Color(0xFF120D09),
    surfaceBright = Color(0xFF3F3832),
    surfaceDim = Color(0xFF18120E),
    onSecondary = Color(0xFF412C19),
    onTertiary = Color(0xFF2E330D),
    onBackground = Color(0xFFECE0D7),
    outline = Color(0xFF9E8E81),
    outlineVariant = Color(0xFF51443A),
    inverseSurface = Color(0xFFECE0D7),
    inverseOnSurface = Color(0xFF362F2A),
    inversePrimary = Color(0xFF8A4B14),
    surfaceTint = Color(0xFFFFB77C),
)

/**
 * Expressive type guides attention with weight. The emphasized styles are what headings,
 * hero text and selected things use; here they are unmistakably heavier than body text.
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
private val BinderyTypography = Typography().run {
    fun TextStyle.heavy(weight: FontWeight = FontWeight.Bold) = copy(fontWeight = weight)
    copy(
        displayLargeEmphasized = displayLargeEmphasized.heavy(),
        displayMediumEmphasized = displayMediumEmphasized.heavy(),
        displaySmallEmphasized = displaySmallEmphasized.heavy().copy(letterSpacing = (-0.5).sp),
        headlineLargeEmphasized = headlineLargeEmphasized.heavy().copy(letterSpacing = (-0.25).sp),
        headlineMediumEmphasized = headlineMediumEmphasized.heavy(),
        headlineSmallEmphasized = headlineSmallEmphasized.heavy(),
        titleLargeEmphasized = titleLargeEmphasized.heavy(),
        titleMediumEmphasized = titleMediumEmphasized.heavy(),
        titleSmallEmphasized = titleSmallEmphasized.heavy(),
        labelLargeEmphasized = labelLargeEmphasized.heavy(),
        labelMediumEmphasized = labelMediumEmphasized.heavy(),
        bodyLargeEmphasized = bodyLargeEmphasized.heavy(FontWeight.SemiBold),
    )
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun BinderyTheme(dark: Boolean = isSystemInDarkTheme(), dynamic: Boolean = true, content: @Composable () -> Unit) {
    val context = LocalContext.current

    val scheme = when {
        dynamic && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S ->
            if (dark) dynamicDarkColorScheme(context) else dynamicLightColorScheme(context)
        dark -> FallbackDark
        else -> FallbackLight
    }

    MaterialExpressiveTheme(
        colorScheme = scheme,
        motionScheme = MotionScheme.expressive(),
        typography = BinderyTypography,
        content = content,
    )
}

/** The page itself: what the book is drawn in, which is the reader's choice, not the app's. */
data class ReaderPalette(val background: Color, val text: Color, val link: Color, val dark: Boolean)

fun readerPalette(theme: ReaderTheme, scheme: ColorScheme, systemDark: Boolean): ReaderPalette = when (theme) {
    ReaderTheme.SYSTEM -> ReaderPalette(scheme.surface, scheme.onSurface, scheme.primary, systemDark)
    ReaderTheme.LIGHT -> ReaderPalette(Color(0xFFFFFFFF), Color(0xFF1B1B1F), Color(0xFF0B57D0), false)
    ReaderTheme.SEPIA -> ReaderPalette(Color(0xFFF6ECD9), Color(0xFF3B2E1E), Color(0xFF8A4B14), false)
    ReaderTheme.DARK -> ReaderPalette(Color(0xFF1C1B1F), Color(0xFFD0CDD4), Color(0xFFA8C7FA), true)
    ReaderTheme.BLACK -> ReaderPalette(Color(0xFF000000), Color(0xFFB4B4B4), Color(0xFF8AB4F8), true)
}
