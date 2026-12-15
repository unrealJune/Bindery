package app.bindery.ui.reader

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.bindery.data.HighlightRow
import kotlinx.coroutines.delay
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/** The contract's colours (docs/CLIENT-API.md §5.1), and how each looks as a solid swatch. */
private val SWATCHES = linkedMapOf(
    "yellow" to Color(0xFFFFD028),
    "green" to Color(0xFF58C86E),
    "blue" to Color(0xFF50A5FF),
    "pink" to Color(0xFFFF69A0),
    "purple" to Color(0xFFA573FA),
)

internal val HIGHLIGHT_COLORS = SWATCHES.keys.toList()

private fun swatch(color: String): Color = SWATCHES[color] ?: SWATCHES.getValue("yellow")

/** What marks.js needs to draw the highlights of each chapter. */
internal fun marksByChapter(highlights: List<PlacedHighlight>): Map<Int, JsonArray> =
    highlights.filter { it.spineIndex != null }.groupBy { it.spineIndex!! }.mapValues { (_, here) ->
        JsonArray(
            here.map { (row) ->
                buildJsonObject {
                    put("id", row.id)
                    put("text", row.text)
                    put("before", row.before)
                    put("after", row.after)
                    put("progression", row.progression)
                    put("color", row.color)
                    put("note", row.note != null)
                }
            },
        )
    }

/** Every highlight in the book, in reading order; one the author has edited away says so. */
@Composable
internal fun HighlightList(highlights: List<PlacedHighlight>, onPick: (PlacedHighlight) -> Unit) {
    if (highlights.isEmpty()) {
        Text(
            "Nothing highlighted yet. Hold a word in the book, then choose Highlight.",
            color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(24.dp),
        )
        return
    }

    LazyColumn(Modifier.fillMaxWidth()) {
        items(highlights, key = { it.row.id }) { highlight ->
            val row = highlight.row
            Row(
                Modifier
                    .fillMaxWidth()
                    .clickable { onPick(highlight) }
                    .padding(horizontal = 24.dp, vertical = 12.dp)
                    .height(IntrinsicSize.Min),
                horizontalArrangement = Arrangement.spacedBy(14.dp),
            ) {
                Box(Modifier.width(4.dp).fillMaxHeight().clip(CircleShape).background(swatch(row.color)))
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    val place = if (highlight.spineIndex == null) "No longer in the book" else row.chapter
                    if (place != null) {
                        Text(
                            place, style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
                            maxLines = 1, overflow = TextOverflow.Ellipsis,
                        )
                    }
                    Text(row.text, style = MaterialTheme.typography.bodyLarge, maxLines = 4, overflow = TextOverflow.Ellipsis)
                    row.note?.let {
                        Text(
                            it, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.primary,
                            maxLines = 4, overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }
        }
    }
}

/**
 * One highlight's colour and note. There is no Save: what is typed is kept shortly after
 * the typing stops, and when the sheet closes.
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun HighlightEditor(row: HighlightRow, onChange: (color: String, note: String) -> Unit, onDelete: () -> Unit) {
    var note by rememberSaveable(row.id) { mutableStateOf(row.note.orEmpty()) }
    var color by rememberSaveable(row.id) { mutableStateOf(row.color) }
    var asking by remember(row.id) { mutableStateOf(false) }
    val change by rememberUpdatedState(onChange)

    LaunchedEffect(row.id, note) {
        delay(600)
        change(color, note)
    }
    DisposableEffect(row.id) { onDispose { change(color, note) } }

    Column(
        Modifier.verticalScroll(rememberScrollState()).imePadding().padding(horizontal = 24.dp).padding(bottom = 24.dp),
        verticalArrangement = Arrangement.spacedBy(18.dp),
    ) {
        Row(Modifier.height(IntrinsicSize.Min), horizontalArrangement = Arrangement.spacedBy(14.dp)) {
            Box(Modifier.width(4.dp).fillMaxHeight().clip(CircleShape).background(swatch(color)))
            Text(row.text, style = MaterialTheme.typography.bodyLarge, maxLines = 6, overflow = TextOverflow.Ellipsis)
        }

        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
            SWATCHES.forEach { (name, shade) ->
                val chosen = name == color
                Box(
                    Modifier
                        .size(44.dp)
                        .clip(CircleShape)
                        .background(shade)
                        .then(if (chosen) Modifier.border(3.dp, MaterialTheme.colorScheme.onSurface, CircleShape) else Modifier)
                        .clickable(role = Role.RadioButton) {
                            color = name
                            change(name, note)
                        }
                        .semantics {
                            contentDescription = name
                            selected = chosen
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    if (chosen) Icon(Icons.Rounded.Check, null, tint = Color.Black)
                }
            }
        }

        OutlinedTextField(
            value = note,
            onValueChange = { note = it.take(8191) },
            label = { Text("Note") },
            minLines = 3,
            modifier = Modifier.fillMaxWidth(),
        )

        // A note took thought to write; a highlight alone is one tap to make again.
        TextButton(
            onClick = { if (note.isBlank() || asking) onDelete() else asking = true },
            colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
        ) {
            Text(if (asking) "Delete the highlight and its note?" else "Delete highlight")
        }
    }
}
