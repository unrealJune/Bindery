package app.bindery.ui.book

import android.app.Application
import android.content.Intent
import android.net.Uri
import android.text.format.DateUtils
import android.text.format.Formatter
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.automirrored.rounded.MenuBook
import androidx.compose.material.icons.automirrored.rounded.OpenInNew
import androidx.compose.material.icons.rounded.CloudDownload
import androidx.compose.material.icons.rounded.DeleteOutline
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearWavyProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.MaterialShapes
import androidx.compose.material3.TextButton
import androidx.compose.material3.toShape
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.text.style.TextAlign
import app.bindery.data.BookRow
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.fromHtml
import androidx.compose.ui.unit.dp
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewModelScope
import androidx.lifecycle.viewmodel.compose.viewModel
import app.bindery.BinderyApp
import app.bindery.data.BookWithPosition
import app.bindery.ui.Cover
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import kotlin.math.roundToInt

class BookViewModel(app: Application, saved: SavedStateHandle) : AndroidViewModel(app) {
    private val graph = (app as BinderyApp).graph
    private val id: String = checkNotNull(saved["id"])

    val book: StateFlow<BookWithPosition?> =
        graph.db.books().observe(id).stateIn(viewModelScope, SharingStarted.WhileSubscribed(5_000), null)

    val downloads: StateFlow<Map<String, Float>> = graph.sync.downloads

    fun download() {
        graph.scope.launch {
            graph.sync.want(id)
            graph.sync.sync(onlyBook = id)
        }
    }

    fun removeDownload() {
        graph.scope.launch { graph.sync.removeDownload(id) }
    }
}

@Composable
fun BookScreen(onBack: () -> Unit, onRead: (String) -> Unit, onTag: (String) -> Unit = {}, model: BookViewModel = viewModel()) {
    val item by model.book.collectAsStateWithLifecycle()
    val downloads by model.downloads.collectAsStateWithLifecycle()

    BookContent(item, item?.let { downloads[it.book.id] }, onBack, onRead, model::download, model::removeDownload, onTag)
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class, ExperimentalLayoutApi::class)
@Composable
fun BookContent(
    item: BookWithPosition?,
    downloading: Float?,
    onBack: () -> Unit,
    onRead: (String) -> Unit,
    onDownload: () -> Unit,
    onRemove: () -> Unit,
    onTag: (String) -> Unit = {},
) {
    val context = LocalContext.current
    val scheme = MaterialTheme.colorScheme
    val type = MaterialTheme.typography

    Scaffold(
        topBar = {
            TopAppBar(
                title = {},
                navigationIcon = { IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Rounded.ArrowBack, "Back") } },
            )
        },
    ) { padding ->
        val book = item?.book ?: return@Scaffold
        val progress = item.progress

        Column(
            Modifier.padding(padding).fillMaxSize().verticalScroll(rememberScrollState()).padding(horizontal = 24.dp).padding(bottom = 32.dp),
            verticalArrangement = Arrangement.spacedBy(24.dp),
        ) {
            // The hero: the book itself, set against one of Material's shapes.
            Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Box(Modifier.padding(bottom = 14.dp), contentAlignment = Alignment.Center) {
                    Box(Modifier.size(248.dp).rotate(-8f).clip(MaterialShapes.Cookie12Sided.toShape()).background(scheme.primaryContainer))
                    Cover(book, Modifier.width(148.dp).aspectRatio(2f / 3f).clip(MaterialTheme.shapes.large))
                    if (book.hasNewContent) {
                        Box(
                            Modifier.align(Alignment.TopEnd).size(68.dp).clip(MaterialShapes.Sunny.toShape()).background(scheme.tertiaryContainer),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text("New", style = type.labelLargeEmphasized, color = scheme.onTertiaryContainer)
                        }
                    }
                }

                Text(book.title, style = type.headlineLargeEmphasized, textAlign = TextAlign.Center)
                if (book.authors.isNotEmpty()) {
                    Text(book.authorLine, style = type.titleMedium, color = scheme.primary, textAlign = TextAlign.Center)
                }
                book.seriesName?.let { series ->
                    val index = book.seriesIndex?.let { if (it % 1.0 == 0.0) it.toInt().toString() else it.toString() }
                    Text(
                        if (index != null) "$series · book $index" else series,
                        style = type.bodyMedium, color = scheme.onSurfaceVariant, textAlign = TextAlign.Center,
                    )
                }
            }

            val size = ButtonDefaults.MediumContainerHeight
            when {
                downloading != null -> Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    LinearWavyProgressIndicator(progress = { downloading }, modifier = Modifier.fillMaxWidth())
                    Text("Downloading… ${(downloading * 100).roundToInt()}%", style = type.labelLarge)
                }

                book.isDownloaded -> Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                    Button(
                        onClick = { onRead(book.id) },
                        shapes = ButtonDefaults.shapesFor(size),
                        contentPadding = ButtonDefaults.contentPaddingFor(size),
                        modifier = Modifier.weight(1f).heightIn(min = size),
                    ) {
                        Icon(Icons.AutoMirrored.Rounded.MenuBook, null, Modifier.size(ButtonDefaults.iconSizeFor(size)))
                        Text(
                            if (progress != null && progress > 0.005) "Continue · ${(progress * 100).roundToInt()}%" else "Start reading",
                            style = ButtonDefaults.textStyleFor(size),
                            modifier = Modifier.padding(start = ButtonDefaults.iconSpacingFor(size)),
                        )
                    }
                    FilledTonalIconButton(
                        onClick = onRemove,
                        shapes = IconButtonDefaults.shapes(),
                        modifier = Modifier.size(IconButtonDefaults.mediumContainerSize(IconButtonDefaults.IconButtonWidthOption.Wide)),
                    ) {
                        Icon(Icons.Rounded.DeleteOutline, "Remove from this device")
                    }
                }

                else -> Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Button(
                        onClick = onDownload,
                        shapes = ButtonDefaults.shapesFor(size),
                        contentPadding = ButtonDefaults.contentPaddingFor(size),
                        enabled = book.fileHref != null,
                        modifier = Modifier.fillMaxWidth().heightIn(min = size),
                    ) {
                        Icon(Icons.Rounded.CloudDownload, null, Modifier.size(ButtonDefaults.iconSizeFor(size)))
                        Text(
                            if (book.remoteSize > 0) "Download · ${Formatter.formatShortFileSize(context, book.remoteSize)}" else "Download",
                            style = ButtonDefaults.textStyleFor(size),
                            modifier = Modifier.padding(start = ButtonDefaults.iconSpacingFor(size)),
                        )
                    }
                    if (book.downloadFailed) {
                        Text(
                            "The last download didn't finish. It will be tried again at the next sync.",
                            style = type.bodySmall, color = scheme.error,
                        )
                    }
                    if (book.fileHref == null) {
                        Text("The server has no EPUB for this book.", style = type.bodySmall)
                    }
                }
            }

            Facts(book)

            book.summary?.takeIf { it.isNotBlank() }?.let { summary ->
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("About", style = type.titleLargeEmphasized)
                    Text(AnnotatedString.fromHtml(summary), style = type.bodyLarge, color = scheme.onSurfaceVariant)
                }
            }

            if (book.tags.isNotEmpty()) {
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    book.tags.take(24).forEach { tag ->
                        Surface(onClick = { onTag(tag) }, color = scheme.surfaceContainerHigh, shape = CircleShape) {
                            Text(tag, style = type.labelLarge, modifier = Modifier.padding(horizontal = 14.dp, vertical = 7.dp))
                        }
                    }
                }
            }

            book.sourceUrl?.let { url ->
                TextButton(onClick = { runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) } }) {
                    Icon(Icons.AutoMirrored.Rounded.OpenInNew, null, Modifier.size(18.dp))
                    Text("Open the source", modifier = Modifier.padding(start = 8.dp))
                }
            }
        }
    }
}

/** What there is to know at a glance, as one connected row of containers. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun Facts(book: BookRow) {
    val context = LocalContext.current
    val facts = listOfNotNull(
        book.chapters?.let { it.toString() to if (it == 1) "chapter" else "chapters" },
        DateUtils.getRelativeTimeSpanString(book.updatedAt, System.currentTimeMillis(), DateUtils.DAY_IN_MILLIS, DateUtils.FORMAT_ABBREV_RELATIVE)
            .toString().lowercase() to "updated",
        book.remoteSize.takeIf { it > 0 }?.let { Formatter.formatShortFileSize(context, it) to "on disk" },
    )
    val outer = 24.dp
    val inner = 6.dp

    Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
        facts.forEachIndexed { index, (value, label) ->
            val start = if (index == 0) outer else inner
            val end = if (index == facts.lastIndex) outer else inner
            Surface(
                color = MaterialTheme.colorScheme.surfaceContainer,
                shape = RoundedCornerShape(topStart = start, bottomStart = start, topEnd = end, bottomEnd = end),
                modifier = Modifier.weight(1f),
            ) {
                Column(Modifier.padding(vertical = 14.dp, horizontal = 8.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                    Text(value, style = MaterialTheme.typography.titleMediumEmphasized, maxLines = 1)
                    Text(label, style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
        }
    }
}
