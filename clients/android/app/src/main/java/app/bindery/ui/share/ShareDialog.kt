package app.bindery.ui.share

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.ErrorOutline
import androidx.compose.material.icons.rounded.Key
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp

sealed interface ShareState {
    data object Sending : ShareState
    data object Sent : ShareState
    data class NeedsSignIn(val message: String) : ShareState
    data class Problem(val message: String, val canRetry: Boolean = false) : ShareState
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun ShareDialog(url: String?, state: ShareState, onClose: () -> Unit, onRetry: () -> Unit, onSignIn: () -> Unit) {
    AlertDialog(
        onDismissRequest = onClose,
        icon = {
            when (state) {
                ShareState.Sending -> LoadingIndicator(Modifier.size(40.dp))
                ShareState.Sent -> Icon(Icons.Rounded.Check, null)
                is ShareState.NeedsSignIn -> Icon(Icons.Rounded.Key, null)
                is ShareState.Problem -> Icon(Icons.Rounded.ErrorOutline, null)
            }
        },
        title = {
            Text(
                when (state) {
                    ShareState.Sending -> "Sending to Bindery…"
                    ShareState.Sent -> "Bindery is fetching it"
                    is ShareState.NeedsSignIn -> "Sign in to add books"
                    is ShareState.Problem -> "Couldn't add that"
                },
            )
        },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                when (state) {
                    ShareState.Sent -> Text("It will show up on your shelf when it's ready.")
                    is ShareState.NeedsSignIn -> Text(state.message)
                    is ShareState.Problem -> Text(state.message)
                    ShareState.Sending -> Unit
                }
                if (url != null) {
                    Text(
                        url, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 2, overflow = TextOverflow.Ellipsis,
                    )
                }
            }
        },
        confirmButton = {
            when {
                state is ShareState.NeedsSignIn -> TextButton(onClick = onSignIn) { Text("Sign in") }
                state is ShareState.Problem && state.canRetry -> TextButton(onClick = onRetry) { Text("Try again") }
                else -> TextButton(onClick = onClose) { Text(if (state == ShareState.Sending) "Cancel" else "Done") }
            }
        },
        dismissButton = if (state is ShareState.NeedsSignIn || (state is ShareState.Problem && state.canRetry)) {
            { TextButton(onClick = onClose) { Text("Not now") } }
        } else null,
    )
}
