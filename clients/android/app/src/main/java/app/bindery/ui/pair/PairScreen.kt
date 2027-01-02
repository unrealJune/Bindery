package app.bindery.ui.pair

import android.content.ActivityNotFoundException
import android.content.Intent
import android.os.Build
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.MenuBook
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialShapes
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.toShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import app.bindery.BinderyApp
import app.bindery.data.ApiException
import app.bindery.data.BinderyApi
import app.bindery.data.RefusedException
import app.bindery.data.SignIn
import app.bindery.data.SignInReturn
import app.bindery.data.UnauthorizedException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import java.io.IOException

@Composable
fun PairScreen(
    signedIn: SignInReturn?,
    canCancel: Boolean,
    onCancel: () -> Unit,
    onSignedInHandled: () -> Unit,
    onPaired: () -> Unit,
) {
    val context = LocalContext.current
    val graph = (context.applicationContext as BinderyApp).graph
    val scope = rememberCoroutineScope()

    var server by rememberSaveable { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var problem by rememberSaveable { mutableStateOf<String?>(null) }

    // Signing in again, to add books or after a refusal, is nearly always to the same server.
    LaunchedEffect(Unit) {
        if (server.isEmpty()) server = graph.prefs.pairingNow()?.serverUrl.orEmpty()
    }

    /** Pairs with the token signing in gave. Returns what went wrong, or null. */
    suspend fun pair(address: String, secret: String): String? {
        val session = BinderyApi(address, secret).session()

        if (BinderyApi.majorOf(session.api.version) != BinderyApi.SUPPORTED_MAJOR) {
            return "That server speaks a newer version of the Bindery API than this app. Update the app."
        }

        // A different server means a different shelf: nothing carries over. The same
        // person pairing with the same server again keeps the highlights they made.
        val old = graph.prefs.pairingNow()
        val same = old?.serverUrl == address && old.accountName == session.account.displayName
        if (old != null && !same) graph.sync.pushReading()
        val unsent = if (old == null || same) 0 else graph.db.highlights().dirty().count { !it.deleted }

        if (unsent > 0) {
            return "Some highlights have not reached ${old?.serverName} yet. Sync with it first, or unpair in Settings to leave them behind."
        }

        // Known to be the same person, not merely two people without a name: only the token
        // changes, and the books stay where they are.
        if (!same || old.accountName == null) graph.sync.unpair(keepHighlights = same)
        // Noted under the old server's invitation, so not the new one's to have.
        if (!same) graph.diagnostics.clear()
        graph.prefs.pair(address, secret, session)
        graph.scope.launch { graph.sync.sync() }
        return null
    }

    fun attempt(work: suspend () -> String?) {
        busy = true
        problem = null

        scope.launch {
            var paired = false
            problem = try {
                work().also { paired = it == null }
            } catch (e: UnauthorizedException) {
                "The server didn't accept that sign-in. Try again."
            } catch (e: RefusedException) {
                e.message
            } catch (e: ApiException) {
                if (e.status == 404) "That address answered, but it isn't a Bindery server new enough for this app."
                else "The server answered with an error (${e.status})."
            } catch (e: IOException) {
                "Couldn't reach that address. Check it, and that this device is on the right network."
            } catch (e: CancellationException) {
                throw e
            } catch (e: RuntimeException) {
                "That address answered, but not like a Bindery server."
            }
            busy = false
            if (paired) onPaired()
        }
    }

    fun address(): String? = BinderyApi.normalize(server)?.toString()?.trimEnd('/').also {
        if (it == null) problem = "That doesn't look like a web address."
    }

    fun signIn() {
        val to = address() ?: return
        problem = null
        scope.launch {
            val attempt = SignIn.start(to)
            graph.prefs.setSignIn(attempt)
            try {
                context.startActivity(Intent(Intent.ACTION_VIEW, attempt.url(Build.MODEL).toUri()))
            } catch (e: ActivityNotFoundException) {
                problem = "Signing in needs a web browser, and this device doesn't have one."
            }
        }
    }

    // Back from the browser. Handling the answer clears it, which would cancel this effect
    // before the code was spent, so the work belongs to the screen instead.
    LaunchedEffect(signedIn) {
        if (signedIn == null) return@LaunchedEffect

        scope.launch {
            val waiting = graph.prefs.signInNow()

            // The state says this is the answer to what this app asked.
            if (waiting == null || waiting.state != signedIn.state) {
                problem = "That sign-in wasn't started here. Try again."
                return@launch
            }

            graph.prefs.setSignIn(null)
            server = waiting.server
            attempt { pair(waiting.server, BinderyApi.redeem(waiting, signedIn.code)) }
        }
        onSignedInHandled()
    }

    PairContent(
        server = server, busy = busy, problem = problem, canCancel = canCancel,
        onServer = { server = it; problem = null }, onSignIn = ::signIn, onCancel = onCancel,
    )
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun PairContent(
    server: String,
    busy: Boolean,
    problem: String?,
    canCancel: Boolean,
    onServer: (String) -> Unit,
    onSignIn: () -> Unit,
    onCancel: () -> Unit,
) {
    val scheme = MaterialTheme.colorScheme
    val size = ButtonDefaults.MediumContainerHeight

    Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.surface) {
        Column(
            Modifier.safeDrawingPadding().imePadding().verticalScroll(rememberScrollState()).padding(horizontal = 28.dp, vertical = 32.dp),
            verticalArrangement = Arrangement.spacedBy(20.dp),
        ) {
            Box(Modifier.padding(bottom = 4.dp)) {
                Box(Modifier.padding(start = 76.dp, top = 8.dp).size(72.dp).clip(MaterialShapes.Sunny.toShape()).background(scheme.tertiaryContainer))
                Box(
                    Modifier.size(120.dp).clip(MaterialShapes.Cookie9Sided.toShape()).background(scheme.primary),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(Icons.AutoMirrored.Rounded.MenuBook, null, Modifier.size(56.dp), scheme.onPrimary)
                }
            }

            Text("Bring your shelf along", style = MaterialTheme.typography.displaySmallEmphasized)

            Text(
"Enter your Bindery server's address and sign in the way you do on the web. You can read your shelf here, and share links to it from other apps.",
                style = MaterialTheme.typography.bodyLarge, color = MaterialTheme.colorScheme.onSurfaceVariant,
            )

            OutlinedTextField(
                value = server, onValueChange = onServer,
                label = { Text("Server address") }, placeholder = { Text("books.example.com") },
                singleLine = true, shape = MaterialTheme.shapes.extraLarge, modifier = Modifier.fillMaxWidth(),
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, imeAction = ImeAction.Go, autoCorrectEnabled = false),
                keyboardActions = KeyboardActions { if (!busy && server.isNotBlank()) onSignIn() },
                supportingText = if (server.trim().startsWith("http://")) {
                    { Text("This address isn't encrypted. Fine on your own network; not across the internet.") }
                } else null,
            )

            problem?.let { Text(it, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodyMedium) }

            Button(
                onClick = onSignIn,
                enabled = !busy && server.isNotBlank(),
                shapes = ButtonDefaults.shapesFor(size),
                contentPadding = ButtonDefaults.contentPaddingFor(size),
                modifier = Modifier.fillMaxWidth().heightIn(min = size),
            ) {
                if (busy) LoadingIndicator(Modifier.size(32.dp), color = scheme.onSurface)
                else Text("Sign in", style = ButtonDefaults.textStyleFor(size))
            }

            if (canCancel) {
                TextButton(onClick = onCancel, modifier = Modifier.align(Alignment.CenterHorizontally)) { Text("Not now") }
            }
        }
    }
}
