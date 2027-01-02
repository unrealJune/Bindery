package app.bindery.ui.settings

import android.text.format.DateUtils
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.MediumFlexibleTopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.MaterialShapes
import androidx.compose.material3.toShape
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.size
import androidx.compose.ui.Alignment
import androidx.compose.ui.draw.clip
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.material.icons.rounded.Dns
import androidx.compose.material.icons.rounded.Sync
import app.bindery.data.Pairing
import app.bindery.sync.SyncState
import app.bindery.ui.ConnectedChoice
import app.bindery.ui.GroupLine
import app.bindery.ui.GroupToggle
import app.bindery.ui.ListGroup
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import app.bindery.BinderyApp
import app.bindery.BuildConfig
import app.bindery.data.SyncSettings
import app.bindery.sync.SyncWorker
import kotlinx.coroutines.launch

@Composable
fun SettingsScreen(onBack: () -> Unit, onPair: () -> Unit, onUnpaired: () -> Unit) {
    val context = LocalContext.current
    val graph = (context.applicationContext as BinderyApp).graph
    val scope = rememberCoroutineScope()

    val pairing by graph.prefs.pairing.collectAsState(initial = null)
    val settings by graph.prefs.sync.collectAsState(initial = SyncSettings())
    val lastSync by graph.prefs.lastSyncAt.collectAsState(initial = null)
    val sync by graph.sync.state.collectAsState()
    val unsent by graph.db.highlights().observeUnsent().collectAsState(initial = 0)

    SettingsContent(
        pairing, settings, lastSync, sync, onBack, onPair,
        onSync = { graph.scope.launch { graph.sync.sync() } },
        onUpdate = { next ->
            scope.launch {
                graph.prefs.update(next)
                if (!next.shareDiagnostics && settings.shareDiagnostics) graph.diagnostics.clear()
                // Asking for everything means everything: books passed over before are wanted now.
                if (next.downloadAll && !settings.downloadAll) {
                    graph.db.books().wantAll()
                    graph.scope.launch { graph.sync.sync() }
                }
            }
        },
        unsent = unsent,
        // Last chance to send them, while the question is on screen.
        onAskUnpair = { graph.scope.launch { graph.sync.pushReading() } },
        onUnpair = {
            scope.launch {
                SyncWorker.cancelAll(context)
                graph.sync.unpair()
                graph.diagnostics.clear()
                onUnpaired()
            }
        },
    )
}

/** What unpairing would lose, or null when that is nothing. */
internal fun unsentWarning(count: Int): String? = when (count) {
    0 -> null
    1 -> "1 highlight has not reached the server and will be lost."
    else -> "$count highlights have not reached the server and will be lost."
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun SettingsContent(
    pairing: Pairing?,
    settings: SyncSettings,
    lastSync: Long?,
    sync: SyncState,
    onBack: () -> Unit,
    onPair: () -> Unit,
    onSync: () -> Unit,
    onUpdate: (SyncSettings) -> Unit,
    onUnpair: () -> Unit,
    unsent: Int = 0,
    onAskUnpair: () -> Unit = {},
) {
    var confirmUnpair by remember { mutableStateOf(false) }
    val scheme = MaterialTheme.colorScheme
    val scroll = TopAppBarDefaults.exitUntilCollapsedScrollBehavior()

    Scaffold(
        modifier = Modifier.nestedScroll(scroll.nestedScrollConnection),
        topBar = {
            MediumFlexibleTopAppBar(
                title = { Text("Settings", fontWeight = androidx.compose.ui.text.font.FontWeight.Bold) },
                navigationIcon = { IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Rounded.ArrowBack, "Back") } },
                scrollBehavior = scroll,
            )
        },
    ) { padding ->
        Column(
            Modifier.padding(padding).fillMaxSize().verticalScroll(rememberScrollState()).padding(horizontal = 16.dp).padding(bottom = 32.dp),
            verticalArrangement = Arrangement.spacedBy(24.dp),
        ) {
            pairing?.let { paired ->
                // The one thing this screen is about: which server, and is it keeping up.
                Surface(
                    color = if (paired.rejected) scheme.errorContainer else scheme.primaryContainer,
                    contentColor = if (paired.rejected) scheme.onErrorContainer else scheme.onPrimaryContainer,
                    shape = MaterialTheme.shapes.extraLarge, modifier = Modifier.fillMaxWidth(),
                ) {
                    Column(Modifier.padding(20.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
                        Row(horizontalArrangement = Arrangement.spacedBy(16.dp), verticalAlignment = Alignment.CenterVertically) {
                            Box(
                                Modifier.size(56.dp).clip(MaterialShapes.Cookie9Sided.toShape())
                                    .background(if (paired.rejected) scheme.error else scheme.primary),
                                contentAlignment = Alignment.Center,
                            ) {
                                Icon(Icons.Rounded.Dns, null, tint = if (paired.rejected) scheme.onError else scheme.onPrimary)
                            }
                            Column(Modifier.weight(1f)) {
                                Text(paired.serverName, style = MaterialTheme.typography.titleLargeEmphasized)
                                Text(paired.serverUrl, style = MaterialTheme.typography.bodyMedium)
                            }
                        }

                        Text(
                            listOfNotNull(
                                listOfNotNull(paired.accountName, paired.deviceName?.let { "as “$it”" }).joinToString(" ").ifEmpty { null },
                                when {
                                    paired.rejected -> "The server no longer accepts this device"
                                    sync.running -> "Syncing now…"
                                    lastSync != null -> "Synced ${DateUtils.getRelativeTimeSpanString(lastSync, System.currentTimeMillis(), DateUtils.MINUTE_IN_MILLIS).toString().lowercase()}"
                                    else -> "Not synced yet"
                                },
                            ).joinToString(" · "),
                            style = MaterialTheme.typography.bodyMedium,
                        )

                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                            if (paired.rejected) {
                                Button(onClick = onPair, shapes = ButtonDefaults.shapes()) { Text("Sign in again") }
                            } else {
                                Button(
                                    onClick = onSync, enabled = !sync.running, shapes = ButtonDefaults.shapes(),
                                    contentPadding = ButtonDefaults.ButtonWithIconContentPadding,
                                ) {
                                    Icon(Icons.Rounded.Sync, null, Modifier.size(ButtonDefaults.IconSize))
                                    Text("Sync now", modifier = Modifier.padding(start = ButtonDefaults.IconSpacing))
                                }
                            }
                            TextButton(onClick = { onAskUnpair(); confirmUnpair = true }) { Text("Unpair") }
                        }
                    }
                }
            }

            ListGroup("Keeping up") {
                GroupToggle(
                    0, 3, "Download every book",
                    "New books and new chapters arrive on their own, ready to read offline. Off downloads only the books you choose.",
                    settings.downloadAll,
                ) { onUpdate(settings.copy(downloadAll = it)) }
                GroupToggle(1, 3, "Download on Wi‑Fi only", "A book you tap to download comes straight away either way.", settings.wifiOnly) {
                    onUpdate(settings.copy(wifiOnly = it))
                }
                GroupToggle(2, 3, "Tell me about new chapters", null, settings.notifyUpdates) { onUpdate(settings.copy(notifyUpdates = it)) }
            }

            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Text(
                    "Check in the background", style = MaterialTheme.typography.titleSmallEmphasized, color = scheme.primary,
                    modifier = Modifier.padding(start = 16.dp),
                )
                ConnectedChoice(
                    listOf(0 to "Never", 1 to "Hourly", 6 to "6 hours", 24 to "Daily"),
                    settings.intervalHours, { onUpdate(settings.copy(intervalHours = it)) },
                )
                Text(
                    "Bindery also checks whenever you open the app or pull down on the shelf.",
                    style = MaterialTheme.typography.bodySmall, color = scheme.onSurfaceVariant, modifier = Modifier.padding(horizontal = 16.dp),
                )
            }

            // Paired with a read-only token, before this app could sign in.
            if (pairing != null && !pairing.rejected && !pairing.canAddBooks) {
                ListGroup("Adding books") {
                    GroupLine(
                        0, 1, "Share links to Bindery", "Sign in on this device to add books from other apps' share menus.",
                        trailing = { TextButton(onClick = onPair) { Text("Sign in") } },
                    )
                }
            }

            ListGroup("Diagnostics") {
                GroupToggle(
                    0, 1, "Share diagnostics",
                    "Battery use and crashes go to the collector your server names, if it names one. Never what you read, or who you are.",
                    settings.shareDiagnostics,
                ) { onUpdate(settings.copy(shareDiagnostics = it)) }
            }

            ListGroup("About") {
                GroupLine(0, 1, "Bindery for Android", "Version ${BuildConfig.VERSION_NAME} · Client API 1")
            }
        }
    }

    if (confirmUnpair) {
        AlertDialog(
            onDismissRequest = { confirmUnpair = false },
            title = { Text("Unpair this device?") },
            text = {
                Text(
                    "Every downloaded book is removed from this device. Nothing changes on the server, and what is already synced is kept there." +
                        unsentWarning(unsent)?.let { "\n\n$it" }.orEmpty(),
                )
            },
            confirmButton = { TextButton(onClick = { confirmUnpair = false; onUnpair() }) { Text("Unpair") } },
            dismissButton = { TextButton(onClick = { confirmUnpair = false }) { Text("Keep") } },
        )
    }
}
