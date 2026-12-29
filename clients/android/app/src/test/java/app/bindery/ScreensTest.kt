package app.bindery

import android.app.Application
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.isDialog
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.unit.dp
import app.bindery.data.BookRow
import app.bindery.data.BookWithPosition
import app.bindery.data.Pairing
import app.bindery.data.ReaderSettings
import app.bindery.data.ReaderTheme
import app.bindery.data.SyncSettings
import app.bindery.sync.SyncState
import app.bindery.ui.book.BookContent
import app.bindery.ui.library.LibraryContent
import app.bindery.ui.pair.PairContent
import app.bindery.data.HighlightRow
import app.bindery.ui.reader.HighlightEditor
import app.bindery.ui.reader.HighlightList
import app.bindery.ui.reader.PlacedHighlight
import app.bindery.ui.reader.ReaderChrome
import app.bindery.ui.reader.ReaderFoot
import app.bindery.ui.reader.TextSettings
import app.bindery.ui.settings.SettingsContent
import app.bindery.ui.share.ShareDialog
import app.bindery.ui.share.ShareState
import app.bindery.ui.theme.BinderyTheme
import app.bindery.ui.theme.readerPalette
import com.github.takahirom.roborazzi.captureRoboImage
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/**
 * Draws every screen with made-up books, light and dark, into build/screens. Nothing is
 * asserted beyond "it composes": the pictures are for a person to look at.
 */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [35], application = Application::class, qualifiers = "w411dp-h914dp-normal-long-notround-any-420dpi-keyshidden-nonav")
class ScreensTest {
    @get:Rule
    val compose = createComposeRule()

    private val now = System.currentTimeMillis()
    private val day = 86_400_000L

    private fun book(id: String, title: String, author: String, chapters: Int, downloaded: Boolean = true, fresh: Boolean = false, series: String? = null) = BookRow(
        id = id, revision = "r", title = title, sortTitle = title, authors = listOf(author), seriesName = series, seriesIndex = series?.let { 2.0 },
        summary = "A lamplighter's apprentice finds that the lamps along the harbour road have started going out on their own, one a night, " +
            "always the one furthest from the sea. Updated weekly.",
        tags = listOf("Fantasy", "Slow burn", "Found family", "Serial", "Ongoing"), chapters = chapters, addedAt = now - 40 * day,
        updatedAt = now - 2 * day, sourceUrl = "https://example.com/s/1", coverHref = null, fileHref = "/f", remoteSha = "a", remoteSize = 1_840_000,
        localSha = if (downloaded) "a" else null, hasNewContent = fresh, lastOpenedAt = null,
    )

    private val shelf = listOf(
        BookWithPosition(book("1", "The Lanterns of Saltmarsh", "Ines Okafor", 212, fresh = true, series = "Harbour Road"), 0.62, now - 3_600_000),
        BookWithPosition(book("2", "A Slate Sky", "Tomas Vey", 48), 0.18, now - 2 * day),
        BookWithPosition(book("3", "The Bookseller's Apprentice", "M. R. Hale", 31), 0.91, now - 5 * day),
        BookWithPosition(book("4", "Winter Engines", "Priya Raman", 120, fresh = true), null, null),
        BookWithPosition(book("5", "Salt and Iron", "Jun Watanabe", 77, downloaded = false), null, null),
        BookWithPosition(book("6", "Small Hours", "Dele Adeyemi", 12), 0.4, null),
        BookWithPosition(book("7", "The Cartographer's Debt", "Lena Fischer", 64), null, null),
        BookWithPosition(book("8", "Understory", "Caro Lindqvist", 9, downloaded = false), null, null),
    )
    private val pairing = Pairing("https://books.example.com", "t", "Home library", "sam", "Pixel", false)

    private fun once(name: String, dark: Boolean, content: @Composable () -> Unit) {
        compose.setContent { BinderyTheme(dark = dark, dynamic = false) { Surface(Modifier.fillMaxSize(), content = content) } }
        compose.waitForIdle()
        compose.onRoot().captureRoboImage("build/screens/$name-${if (dark) "dark" else "light"}.png")
    }

    @Test fun libraryLight() = once("library", false) { LibraryContent(shelf, SyncState(), mapOf("5" to 0.4f), pairing, now - 600_000, {}, {}, {}, {}, {}) }
    @Test fun libraryDark() = once("library", true) { LibraryContent(shelf, SyncState(), mapOf("5" to 0.4f), pairing, now - 600_000, {}, {}, {}, {}, {}) }
    @Test fun libraryTag() = once("library-tag", false) {
        val tag = shelf.flatMap { it.book.tags }.firstOrNull()
        LibraryContent(shelf, SyncState(), emptyMap(), pairing, now - 600_000, {}, {}, {}, {}, {}, tag = tag)
    }
    @Test fun libraryEmpty() = once("library-empty", false) { LibraryContent(emptyList(), SyncState(), emptyMap(), pairing, now, {}, {}, {}, {}, {}) }

    @Test fun bookLight() = once("book", false) { BookContent(shelf[0], null, {}, {}, {}, {}) }
    @Test fun bookDark() = once("book", true) { BookContent(shelf[0], null, {}, {}, {}, {}) }
    @Test fun bookRemote() = once("book-remote", false) { BookContent(shelf[4], null, {}, {}, {}, {}) }

    @Test fun settingsLight() = once("settings", false) { SettingsContent(pairing, SyncSettings(), now - 600_000, SyncState(), {}, {}, {}, {}, {}) }
    @Test fun settingsDark() = once("settings", true) { SettingsContent(pairing, SyncSettings(), now - 600_000, SyncState(), {}, {}, {}, {}, {}) }

    @Test fun pairLight() = once("pair", false) { PairContent("books.example.com", false, null, false, {}, {}, {}) }
    @Test fun pairDark() = once("pair", true) { PairContent("http://books.example.com", false, "That sign-in expired. Try again.", true, {}, {}, {}) }

    @Test fun shareSent() = share("share-sent", ShareState.Sent)
    @Test fun shareSignIn() = share("share-sign-in", ShareState.NeedsSignIn("This device can read your shelf but not add to it. Sign in to let it, then share this again."))
    @Test fun shareProblem() = share("share-problem", ShareState.Problem("Couldn't reach Home library.", canRetry = true))

    /** A dialog is a window of its own, so it is the dialog that is captured. */
    private fun share(name: String, state: ShareState) {
        compose.setContent { BinderyTheme(dark = false, dynamic = false) { ShareDialog("https://example.com/story/1", state, {}, {}, {}) } }
        compose.waitForIdle()
        compose.onNode(isDialog()).captureRoboImage("build/screens/$name-light.png")
    }

    @Composable
    private fun Page(dark: Boolean) {
        Box(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.surface)) {
            Text(
                "The lamp at the end of the harbour road had gone out again. Ines counted them as she walked, as she did every evening, " +
                    "and every evening the count came up one short.\n\nShe set the ladder against the post and climbed.",
                style = MaterialTheme.typography.bodyLarge, modifier = Modifier.padding(horizontal = 28.dp, vertical = 150.dp),
            )
            ReaderChrome(
                true, "The Lanterns of Saltmarsh", "Chapter 132: The Last Lamp", true, true,
                "Kobo is at 71%", {}, {}, {}, {}, {}, {},
            )
            ReaderFoot(
                total = 0.62, page = 3, pages = 9, paged = true,
                color = MaterialTheme.colorScheme.onSurface, link = MaterialTheme.colorScheme.primary,
                returnTo = 0.18, chapterAt = { "Chapter 132" }, chapters = emptyList(),
                onTap = {}, onBack = {}, onScrubStart = {}, onScrub = {}, onScrubEnd = {}, onSeek = {},
                modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = 16.dp),
            )
        }
    }

    /** The quiet foot alone, as it sits under the text while reading. */
    @Test fun readerFoot() = once("reader-foot", false) {
        Box(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.surface)) {
            ReaderFoot(
                total = 0.62, page = 3, pages = 9, paged = true,
                color = MaterialTheme.colorScheme.onSurface, link = MaterialTheme.colorScheme.primary,
                returnTo = 0.18, chapterAt = { "Chapter 132" }, chapters = emptyList(),
                onTap = {}, onBack = {}, onScrubStart = {}, onScrub = {}, onScrubEnd = {}, onSeek = {},
                modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = 16.dp),
            )
        }
    }

    @Test fun readerLight() = once("reader", false) { Page(false) }
    @Test fun readerDark() = once("reader", true) { Page(true) }

    private fun marked(id: String, color: String, text: String, note: String?, chapter: Int?) = PlacedHighlight(
        HighlightRow(id, "1", text, note, color, null, null, null, chapter ?: 0, 0.1, 0.1, "Chapter ${chapter ?: 9}", now, now), chapter,
    )

    private val marks = listOf(
        marked("a", "yellow", "Every evening the count came up one short.", null, 3),
        marked("b", "blue", "She set the ladder against the post and climbed, and did not look down at the water.", "First time she goes up alone.", 12),
        marked("c", "pink", "The keeper's name was never Tobias.", "Retconned?", null),
    )

    @Test fun highlights() = once("highlights", false) { HighlightList(marks) {} }
    @Test fun highlightsDark() = once("highlights", true) { HighlightList(marks) {} }
    @Test fun highlightEditor() = once("highlight-editor", false) { HighlightEditor(marks[1].row, { _, _ -> }, {}) }

    @Test fun textSettings() = once("text-settings", false) {
        TextSettings(ReaderSettings(theme = ReaderTheme.SEPIA), readerPalette(ReaderTheme.SEPIA, MaterialTheme.colorScheme, false)) {}
    }
}
