package app.bindery

import android.content.Intent
import android.os.Bundle
import android.view.KeyEvent
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.navigation.NavType
import androidx.navigation.compose.NavHost
import androidx.navigation.compose.composable
import androidx.navigation.compose.rememberNavController
import androidx.navigation.navArgument
import app.bindery.ui.book.BookScreen
import app.bindery.ui.library.LibraryScreen
import app.bindery.ui.pair.PairScreen
import app.bindery.ui.reader.ReaderScreen
import app.bindery.ui.settings.SettingsScreen
import app.bindery.data.Handoff
import app.bindery.data.SignInReturn
import app.bindery.ui.theme.BinderyTheme
import kotlinx.coroutines.flow.map

class MainActivity : ComponentActivity() {

    /** Set while a book is open: true for volume-down (next page), false for volume-up. */
    var volumeKeys: ((Boolean) -> Unit)? = null

    private var signedIn by mutableStateOf<SignInReturn?>(null)
    private var wantsSignIn by mutableStateOf(false)
    private var handoff by mutableStateOf<Handoff?>(null)

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null) {
            signedIn = intent.signedIn()
            wantsSignIn = intent.action == ACTION_SIGN_IN
            handoff = intent.handoff()
        }

        val graph = (application as BinderyApp).graph

        setContent {
            BinderyTheme {
                // Unknown, then paired or not: the first frame must not guess, or a paired
                // person sees the pairing screen flash by on every launch.
                val paired by graph.prefs.pairing.map<_, Boolean?> { it != null }.collectAsState(initial = null)

                Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.surface) {
                    when (val isPaired = paired) {
                        null -> Box(Modifier.fillMaxSize())
                        else -> {
                            val nav = rememberNavController()
                            var tag by androidx.compose.runtime.saveable.rememberSaveable { mutableStateOf<String?>(null) }

                            // A place from another device: keep it if it is newer than the
                            // one held here, then open the book. The reader starts from the
                            // stored position, and the next sync carries it to the server.
                            val pickup = handoff
                            LaunchedEffect(pickup) {
                                if (pickup != null) {
                                    handoff = null
                                    val book = graph.db.books().find(pickup.bookId)
                                    if (isPaired && book != null) {
                                        val held = graph.db.positions().find(pickup.bookId)
                                        if (held == null || held.readAt < pickup.readAt) {
                                            graph.db.positions().upsert(pickup.toRow())
                                        }
                                        nav.navigate(if (book.isDownloaded) "reader/${book.id}" else "book/${book.id}")
                                    }
                                }
                            }

                            LaunchedEffect(signedIn, wantsSignIn) {
                                if (signedIn != null || wantsSignIn) {
                                    wantsSignIn = false
                                    if (nav.currentDestination?.route != "pair") nav.navigate("pair")
                                }
                            }

                            NavHost(nav, startDestination = if (isPaired) "library" else "pair") {
                                composable("pair") {
                                    PairScreen(
                                        signedIn = signedIn,
                                        onSignedInHandled = { signedIn = null },
                                        canCancel = nav.previousBackStackEntry != null,
                                        onCancel = { nav.popBackStack() },
                                        onPaired = {
                                            nav.navigate("library") { popUpTo(0) }
                                        },
                                    )
                                }
                                composable("library") {
                                    LibraryScreen(
                                        onRead = { nav.navigate("reader/$it") },
                                        onDetails = { nav.navigate("book/$it") },
                                        onSettings = { nav.navigate("settings") },
                                        onPair = { nav.navigate("pair") },
                                        tag = tag,
                                        onTag = { tag = it },
                                    )
                                }
                                composable("book/{id}", listOf(navArgument("id") { type = NavType.StringType })) {
                                    BookScreen(
                                        onBack = { nav.popBackStack() },
                                        onRead = { nav.navigate("reader/$it") },
                                        // A tag on a book is a way back to the shelf, narrowed to it.
                                        onTag = { tag = it; nav.popBackStack("library", inclusive = false) },
                                    )
                                }
                                composable("reader/{id}", listOf(navArgument("id") { type = NavType.StringType })) {
                                    ReaderScreen(onBack = { nav.popBackStack() })
                                }
                                composable("settings") {
                                    SettingsScreen(
                                        onBack = { nav.popBackStack() },
                                        onPair = { nav.navigate("pair") },
                                        onUnpaired = { nav.navigate("pair") { popUpTo(0) } },
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        intent.signedIn()?.let { signedIn = it }
        if (intent.action == ACTION_SIGN_IN) wantsSignIn = true
        intent.handoff()?.let { handoff = it }
    }

    override fun onKeyDown(keyCode: Int, event: KeyEvent): Boolean {
        val handler = volumeKeys
        if (handler != null && (keyCode == KeyEvent.KEYCODE_VOLUME_DOWN || keyCode == KeyEvent.KEYCODE_VOLUME_UP)) {
            handler(keyCode == KeyEvent.KEYCODE_VOLUME_DOWN)
            return true
        }
        return super.onKeyDown(keyCode, event)
    }

    override fun onKeyUp(keyCode: Int, event: KeyEvent): Boolean {
        // Swallowed too, or the system plays its volume tick for a key that turned a page.
        if (volumeKeys != null && (keyCode == KeyEvent.KEYCODE_VOLUME_DOWN || keyCode == KeyEvent.KEYCODE_VOLUME_UP)) return true
        return super.onKeyUp(keyCode, event)
    }

    /** docs/CLIENT-API.md §4.6 — a place handed over by another device, usually as a QR code. */
    private fun Intent.handoff(): Handoff? =
        if (action == Intent.ACTION_VIEW) Handoff.parse(dataString) else null

    /** docs/CLIENT-API.md §2.2 — the browser coming back from signing in. */
    private fun Intent.signedIn(): SignInReturn? =
        if (action == Intent.ACTION_VIEW) SignInReturn.parse(dataString) else null

    companion object {
        /** Open on the sign-in screen: how the share sheet sends someone who can't add books yet. */
        const val ACTION_SIGN_IN = "app.bindery.SIGN_IN"
    }
}
