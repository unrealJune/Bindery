package app.bindery

import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import app.bindery.data.ApiException
import app.bindery.data.BinderyApi
import app.bindery.data.NotAllowedException
import app.bindery.data.Prefs
import app.bindery.data.RefusedException
import app.bindery.data.UnauthorizedException
import app.bindery.data.sharedUrl
import app.bindery.ui.share.ShareDialog
import app.bindery.ui.share.ShareState
import app.bindery.ui.theme.BinderyTheme
import java.io.IOException
import kotlinx.coroutines.delay

/**
 * Bindery in the share sheet: sends a shared link to the server and says how that went, over
 * whatever app it was shared from. The book itself arrives by syncing, like any other.
 */
class ShareActivity : ComponentActivity() {

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val prefs = (application as BinderyApp).graph.prefs
        val url = sharedUrl(intent.takeIf { it.action == Intent.ACTION_SEND }?.getStringExtra(Intent.EXTRA_TEXT))

        setContent {
            BinderyTheme {
                var state by remember { mutableStateOf<ShareState>(ShareState.Sending) }
                var attempt by remember { mutableIntStateOf(0) }

                LaunchedEffect(attempt) {
                    state = ShareState.Sending
                    state = send(prefs, url)
                    if (state == ShareState.Sent) {
                        delay(SENT_FOR_MS)
                        finish()
                    }
                }

                ShareDialog(
                    url, state, onClose = ::finish, onRetry = { attempt++ },
                    onSignIn = {
                        startActivity(
                            Intent(this, MainActivity::class.java).setAction(MainActivity.ACTION_SIGN_IN)
                                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                        )
                        finish()
                    },
                )
            }
        }
    }

    private companion object {
        const val SENT_FOR_MS = 1_600L
    }
}

/** Sends one link. Never throws for what a network or a server can do. */
internal suspend fun send(prefs: Prefs, url: String?): ShareState {
    if (url == null) return ShareState.Problem("There's no web link in what was shared.")
    val pairing = prefs.pairingNow() ?: return ShareState.NeedsSignIn("Sign in to your Bindery server first, then share this again.")

    return try {
        BinderyApi(pairing.serverUrl, pairing.token).ingest(url)
        ShareState.Sent
    } catch (e: NotAllowedException) {
        ShareState.NeedsSignIn("This device can read your shelf but not add to it. Sign in to let it, then share this again.")
    } catch (e: UnauthorizedException) {
        prefs.setRejected(true)
        ShareState.NeedsSignIn("${pairing.serverName} no longer accepts this device. Sign in, then share this again.")
    } catch (e: RefusedException) {
        ShareState.Problem(e.message ?: "The server couldn't use that link.")
    } catch (e: ApiException) {
        ShareState.Problem(
            if (e.status == 404 || e.status == 405) "${pairing.serverName} needs updating before it can take links from this app."
            else "The server answered with an error (${e.status}).",
            canRetry = e.status >= 500,
        )
    } catch (e: IOException) {
        ShareState.Problem("Couldn't reach ${pairing.serverName}.", canRetry = true)
    }
}
