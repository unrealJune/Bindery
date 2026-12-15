package app.bindery.ui.pair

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
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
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
import app.bindery.BinderyApp
import app.bindery.data.ApiException
import app.bindery.data.BinderyApi
import app.bindery.data.UnauthorizedException
import kotlinx.coroutines.launch
import java.io.IOException

/** What a `bindery://pair` link carried. Shown for the person to confirm, never acted on alone. */
data class PairRequest(val server: String, val token: String)

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun PairScreen(request: PairRequest?, canCancel: Boolean, onCancel: () -> Unit, onPaired: () -> Unit) {
    val graph = (LocalContext.current.applicationContext as BinderyApp).graph
    val scope = rememberCoroutineScope()

    var server by rememberSaveable(request) { mutableStateOf(request?.server.orEmpty()) }
    var token by rememberSaveable(request) { mutableStateOf(request?.token.orEmpty()) }
    var busy by rememberSaveable { mutableStateOf(false) }
    var problem by rememberSaveable { mutableStateOf<String?>(null) }

    fun connect() {
        val url = BinderyApi.normalize(server)
        if (url == null) {
            problem = "That doesn't look like a web address."
            return
        }

        busy = true
        problem = null

        scope.launch {
            problem = try {
                val address = url.toString().trimEnd('/')
                val session = BinderyApi(address, token.trim()).session()

                if (BinderyApi.majorOf(session.api.version) != BinderyApi.SUPPORTED_MAJOR) {
                    "That server speaks a newer version of the Bindery API than this app. Update the app."
                } else {
                    // A different server means a different shelf: nothing carries over. The same
                    // person pairing with the same server again keeps the highlights they made.
                    val old = graph.prefs.pairingNow()
                    val same = old?.serverUrl == address && old.accountName == session.account.displayName
                    if (old != null && !same) graph.sync.pushReading()
                    val unsent = if (old == null || same) 0 else graph.db.highlights().dirty().count { !it.deleted }

                    if (unsent > 0) {
                        "Some highlights have not reached ${old?.serverName} yet. Sync with it first, or unpair in Settings to leave them behind."
                    } else {
                        graph.sync.unpair(keepHighlights = same)
                        graph.prefs.pair(address, token.trim(), session)
                        graph.scope.launch { graph.sync.sync() }
                        onPaired()
                        null
                    }
                }
            } catch (e: UnauthorizedException) {
                "The server didn't accept that token. Issue a new one under Readers and try again."
            } catch (e: ApiException) {
                if (e.status == 404) "That address answered, but it isn't a Bindery server new enough for this app."
                else "The server answered with an error (${e.status})."
            } catch (e: IOException) {
                "Couldn't reach that address. Check it, and that this device is on the right network."
            } catch (e: RuntimeException) {
                "That address answered, but not like a Bindery server."
            }
            busy = false
        }
    }

    PairContent(
        fromLink = request != null, server = server, token = token, busy = busy, problem = problem, canCancel = canCancel,
        onServer = { server = it; problem = null }, onToken = { token = it; problem = null }, onConnect = ::connect, onCancel = onCancel,
    )
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun PairContent(
    fromLink: Boolean,
    server: String,
    token: String,
    busy: Boolean,
    problem: String?,
    canCancel: Boolean,
    onServer: (String) -> Unit,
    onToken: (String) -> Unit,
    onConnect: () -> Unit,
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

            Text(if (fromLink) "Pair with this server?" else "Bring your shelf along", style = MaterialTheme.typography.displaySmallEmphasized)

            Text(
                if (fromLink) "A link asked to pair this device. Check the address is your Bindery server before connecting."
                else "In Bindery, open Readers and issue a token for this device. Then enter your server's address and the token here — or tap the pairing link Bindery shows you.",
                style = MaterialTheme.typography.bodyLarge, color = MaterialTheme.colorScheme.onSurfaceVariant,
            )

            OutlinedTextField(
                value = server, onValueChange = onServer,
                label = { Text("Server address") }, placeholder = { Text("books.example.com") },
                singleLine = true, shape = MaterialTheme.shapes.extraLarge, modifier = Modifier.fillMaxWidth(),
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, imeAction = ImeAction.Next, autoCorrectEnabled = false),
                supportingText = if (server.trim().startsWith("http://")) {
                    { Text("This address isn't encrypted. Fine on your own network; not across the internet.") }
                } else null,
            )

            OutlinedTextField(
                value = token, onValueChange = onToken,
                label = { Text("Device token") },
                singleLine = true, shape = MaterialTheme.shapes.extraLarge, modifier = Modifier.fillMaxWidth(),
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, imeAction = ImeAction.Done, autoCorrectEnabled = false),
            )

            problem?.let { Text(it, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodyMedium) }

            Button(
                onClick = onConnect,
                enabled = !busy && server.isNotBlank() && token.isNotBlank(),
                shapes = ButtonDefaults.shapesFor(size),
                contentPadding = ButtonDefaults.contentPaddingFor(size),
                modifier = Modifier.fillMaxWidth().heightIn(min = size),
            ) {
                if (busy) LoadingIndicator(Modifier.size(32.dp), color = scheme.onSurface)
                else Text("Connect", style = ButtonDefaults.textStyleFor(size))
            }

            if (canCancel) {
                TextButton(onClick = onCancel, modifier = Modifier.align(Alignment.CenterHorizontally)) { Text("Not now") }
            }
        }
    }
}
