package app.bindery.ui.library

import android.Manifest
import android.app.Application
import android.os.Build
import android.text.format.DateUtils
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.CloudDownload
import androidx.compose.material.icons.rounded.ErrorOutline
import androidx.compose.material.icons.rounded.Search
import androidx.compose.material.icons.rounded.Settings
import androidx.compose.material3.CircularWavyProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.LinearWavyProgressIndicator
import androidx.compose.material3.TextField
import androidx.compose.ui.focus.focusRequester
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.material.icons.automirrored.rounded.MenuBook
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.heightIn
import app.bindery.ui.ConnectedChoice
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LargeFlexibleTopAppBar
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialShapes
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.carousel.HorizontalMultiBrowseCarousel
import androidx.compose.material3.carousel.rememberCarouselState
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.material3.pulltorefresh.PullToRefreshDefaults
import androidx.compose.material3.pulltorefresh.rememberPullToRefreshState
import androidx.compose.material3.toShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewModelScope
import androidx.lifecycle.viewmodel.compose.viewModel
import app.bindery.BinderyApp
import app.bindery.data.BookWithPosition
import app.bindery.data.Pairing
import app.bindery.sync.SyncState
import app.bindery.ui.Cover
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import kotlin.math.roundToInt

class LibraryViewModel(app: Application) : AndroidViewModel(app) {
    private val graph = (app as BinderyApp).graph

    /** Null until the database has answered, so "empty" is never shown for "not loaded yet". */
    val books: StateFlow<List<BookWithPosition>?> =
        graph.db.books().observeAll().stateIn(viewModelScope, SharingStarted.WhileSubscribed(5_000), null)

    val sync: StateFlow<SyncState> = graph.sync.state
    val downloads: StateFlow<Map<String, Float>> = graph.sync.downloads
    val pairing: StateFlow<Pairing?> = graph.prefs.pairing.stateIn(viewModelScope, SharingStarted.Eagerly, null)
    val lastSync: StateFlow<Long?> = graph.prefs.lastSyncAt.stateIn(viewModelScope, SharingStarted.Eagerly, null)

    fun refresh() {
        graph.scope.launch { graph.sync.sync() }
    }

    suspend fun shouldAskForNotifications(): Boolean =
        Build.VERSION.SDK_INT >= 33 && !graph.prefs.askedForNotifications.first()

    fun askedForNotifications() {
        viewModelScope.launch { graph.prefs.setAskedForNotifications() }
    }
}

private enum class Filter(val label: String) { ALL("All"), UPDATED("New"), UNREAD("Unread"), ON_DEVICE("Offline") }

@Composable
fun LibraryScreen(
    onRead: (String) -> Unit,
    onDetails: (String) -> Unit,
    onSettings: () -> Unit,
    onPair: () -> Unit,
    tag: String? = null,
    onTag: (String?) -> Unit = {},
    model: LibraryViewModel = viewModel(),
) {
    val books by model.books.collectAsStateWithLifecycle()
    val sync by model.sync.collectAsStateWithLifecycle()
    val downloads by model.downloads.collectAsStateWithLifecycle()
    val pairing by model.pairing.collectAsStateWithLifecycle()
    val lastSync by model.lastSync.collectAsStateWithLifecycle()

    val notifications = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { }
    LaunchedEffect(Unit) {
        if (model.shouldAskForNotifications()) {
            model.askedForNotifications()
            notifications.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
    }

    LibraryContent(books, sync, downloads, pairing, lastSync, model::refresh, onRead, onDetails, onSettings, onPair, tag, onTag)
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun LibraryContent(
    books: List<BookWithPosition>?,
    sync: SyncState,
    downloads: Map<String, Float>,
    pairing: Pairing?,
    lastSync: Long?,
    onRefresh: () -> Unit,
    onRead: (String) -> Unit,
    onDetails: (String) -> Unit,
    onSettings: () -> Unit,
    onPair: () -> Unit,
    tag: String? = null,
    onTag: (String?) -> Unit = {},
) {
    var searching by rememberSaveable { mutableStateOf(false) }
    var query by rememberSaveable { mutableStateOf("") }
    var filter by rememberSaveable { mutableStateOf(Filter.ALL) }
    var pulled by remember { mutableStateOf(false) }

    if (!sync.running) pulled = false

    val all = books.orEmpty()
    val grid = androidx.compose.foundation.lazy.grid.rememberLazyGridState()
    val searchFocus = remember { androidx.compose.ui.focus.FocusRequester() }
    val keyboard = androidx.compose.ui.platform.LocalSoftwareKeyboardController.current

    // The field is the first thing in the grid, so it only exists once the grid is at the
    // top: go there first, or there is nothing to give the keyboard to.
    LaunchedEffect(searching) {
        if (searching) {
            grid.scrollToItem(0)
            runCatching { searchFocus.requestFocus() }
            keyboard?.show()
        }
    }

    // The tags worth offering: the ones most books share, with the chosen one always there.
    val tags = remember(all, tag) {
        val counted = all.flatMap { it.book.tags }.groupingBy { it }.eachCount()
        val common = counted.entries.sortedWith(compareByDescending<Map.Entry<String, Int>> { it.value }.thenBy { it.key.lowercase() })
            .take(40).map { it.key }
        if (tag != null && tag !in common) listOf(tag) + common else common
    }

    val shown = remember(all, query, filter, tag) {
        all.filter { item ->
            val book = item.book
            val matches = query.isBlank() || book.title.contains(query, true) ||
                book.authors.any { it.contains(query, true) } || book.seriesName?.contains(query, true) == true ||
                book.tags.any { it.contains(query, true) }
            matches && (tag == null || book.tags.any { it.equals(tag, true) }) && when (filter) {
                Filter.ALL -> true
                Filter.UPDATED -> book.hasNewContent
                Filter.UNREAD -> item.progress == null
                Filter.ON_DEVICE -> book.isDownloaded
            }
        }
    }
    val recent = remember(all) {
        all.filter { it.book.isDownloaded && (it.readAt != null || it.book.lastOpenedAt != null) }
            .sortedByDescending { maxOf(it.readAt ?: 0, it.book.lastOpenedAt ?: 0) }
            .take(10)
    }

    val scroll = TopAppBarDefaults.exitUntilCollapsedScrollBehavior()

    Scaffold(
        modifier = Modifier.nestedScroll(scroll.nestedScrollConnection),
        topBar = {
            LargeFlexibleTopAppBar(
                title = { Text(pairing?.serverName ?: "Bindery", fontWeight = FontWeight.Bold, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                subtitle = {
                    Text(
                        when {
                            sync.running && downloads.isNotEmpty() -> "Downloading ${downloads.size} of your books…"
                            sync.running -> "Checking for new chapters…"
                            books == null -> ""
                            else -> listOfNotNull(
                                "${all.size} ${if (all.size == 1) "book" else "books"}",
                                lastSync?.let { "synced ${DateUtils.getRelativeTimeSpanString(it, System.currentTimeMillis(), DateUtils.MINUTE_IN_MILLIS).toString().lowercase()}" },
                            ).joinToString(" · ")
                        },
                    )
                },
                actions = {
                    IconButton(onClick = { searching = !searching; if (!searching) query = "" }) {
                        Icon(if (searching) Icons.Rounded.Close else Icons.Rounded.Search, if (searching) "Close search" else "Search")
                    }
                    IconButton(onClick = onSettings) { Icon(Icons.Rounded.Settings, "Settings") }
                },
                scrollBehavior = scroll,
            )
        },
    ) { padding ->
        val refreshState = rememberPullToRefreshState()

        PullToRefreshBox(
            isRefreshing = pulled && sync.running,
            onRefresh = { pulled = true; onRefresh() },
            state = refreshState,
            modifier = Modifier.padding(padding).fillMaxSize(),
            indicator = {
                PullToRefreshDefaults.LoadingIndicator(
                    state = refreshState, isRefreshing = pulled && sync.running, modifier = Modifier.align(Alignment.TopCenter),
                )
            },
        ) {
            LazyVerticalGrid(
                state = grid,
                columns = GridCells.Adaptive(minSize = 108.dp),
                contentPadding = PaddingValues(start = 16.dp, end = 16.dp, bottom = 32.dp),
                horizontalArrangement = Arrangement.spacedBy(12.dp),
                verticalArrangement = Arrangement.spacedBy(16.dp),
                modifier = Modifier.fillMaxSize(),
            ) {
                val wide: (androidx.compose.foundation.lazy.grid.LazyGridItemSpanScope) -> GridItemSpan = { GridItemSpan(it.maxLineSpan) }

                val notice = when {
                    pairing?.rejected == true -> "This device is no longer paired, so nothing new will arrive. Your downloaded books still open."
                    else -> sync.error
                }
                if (notice != null) {
                    item(key = "notice", span = wide) {
                        Notice(notice, if (pairing?.rejected == true) "Pair again" else "Try again") {
                            if (pairing?.rejected == true) onPair() else onRefresh()
                        }
                    }
                }

                if (searching) {
                    item(key = "search", span = wide) {
                        TextField(
                            value = query, onValueChange = { query = it },
                            placeholder = { Text("Search your shelf") },
                            leadingIcon = { Icon(Icons.Rounded.Search, null) },
                            singleLine = true, shape = CircleShape,
                            keyboardOptions = androidx.compose.foundation.text.KeyboardOptions(
                                imeAction = androidx.compose.ui.text.input.ImeAction.Search,
                            ),
                            keyboardActions = androidx.compose.foundation.text.KeyboardActions(onSearch = { keyboard?.hide() }),
                            colors = TextFieldDefaults.colors(
                                focusedIndicatorColor = Color.Transparent, unfocusedIndicatorColor = Color.Transparent,
                                focusedContainerColor = MaterialTheme.colorScheme.surfaceContainerHigh,
                                unfocusedContainerColor = MaterialTheme.colorScheme.surfaceContainerHigh,
                            ),
                            modifier = Modifier.fillMaxWidth().focusRequester(searchFocus),
                        )
                    }
                }

                if (recent.isNotEmpty() && query.isBlank() && filter == Filter.ALL && tag == null) {
                    item(key = "hero", span = wide) { ContinueHero(recent.first(), onRead) }
                    if (recent.size > 1) item(key = "recent", span = wide) { RecentlyRead(recent.drop(1), onRead) }
                }

                if (all.isNotEmpty()) {
                    item(key = "filters", span = wide) {
                        val fresh = all.count { it.book.hasNewContent }
                        ConnectedChoice(
                            Filter.entries.map { it to if (it == Filter.UPDATED && fresh > 0) "${it.label} · $fresh" else it.label },
                            filter, { filter = it }, Modifier.padding(top = 4.dp),
                        )
                    }
                }

                if (tags.isNotEmpty()) {
                    item(key = "tags", span = wide) {
                        androidx.compose.foundation.lazy.LazyRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            items(tags.size, key = { tags[it] }) { index ->
                                val name = tags[index]
                                androidx.compose.material3.FilterChip(
                                    selected = name == tag,
                                    onClick = { onTag(if (name == tag) null else name) },
                                    label = { Text(name, maxLines = 1) },
                                    shape = CircleShape,
                                )
                            }
                        }
                    }
                }

                items(shown, key = { it.book.id }) { item ->
                    BookCell(
                        item, downloads[item.book.id],
                        onClick = { if (item.book.isDownloaded) onRead(item.book.id) else onDetails(item.book.id) },
                        onLongClick = { onDetails(item.book.id) },
                        modifier = Modifier.animateItem(),
                    )
                }

                if (books != null && shown.isEmpty()) {
                    item(key = "empty", span = wide) {
                        Empty(
                            if (all.isEmpty()) "Your shelf is empty" else "Nothing matches",
                            if (all.isEmpty()) "Add a book in Bindery and it will appear here, downloaded and ready to read offline."
                            else if (tag != null) "Nothing tagged $tag matches. Tap the tag again to clear it."
                            else "Try a different search or filter.",
                            busy = all.isEmpty() && sync.running,
                        )
                    }
                }
            }
        }
    }
}

/** The screen's one hero: the book in hand, and the single most likely thing to do next. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun ContinueHero(item: BookWithPosition, onRead: (String) -> Unit) {
    val scheme = MaterialTheme.colorScheme
    val progress = (item.progress ?: 0.0).toFloat()

    Surface(
        onClick = { onRead(item.book.id) },
        color = scheme.primaryContainer, contentColor = scheme.onPrimaryContainer,
        shape = MaterialTheme.shapes.extraLarge, modifier = Modifier.fillMaxWidth(),
    ) {
        Row(Modifier.padding(16.dp), horizontalArrangement = Arrangement.spacedBy(16.dp), verticalAlignment = Alignment.CenterVertically) {
            Cover(item.book, Modifier.width(104.dp).aspectRatio(2f / 3f).clip(MaterialTheme.shapes.large))

            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Text(
                    if (item.book.hasNewContent) "New chapters" else "Continue reading",
                    style = MaterialTheme.typography.labelLargeEmphasized, color = scheme.primary,
                )
                Text(item.book.title, style = MaterialTheme.typography.headlineSmallEmphasized, maxLines = 2, overflow = TextOverflow.Ellipsis)
                if (item.book.authors.isNotEmpty()) {
                    Text(item.book.authorLine, style = MaterialTheme.typography.bodyMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }

                Row(Modifier.padding(top = 6.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    Button(
                        onClick = { onRead(item.book.id) }, shapes = ButtonDefaults.shapes(),
                        contentPadding = ButtonDefaults.ButtonWithIconContentPadding,
                    ) {
                        Icon(Icons.AutoMirrored.Rounded.MenuBook, null, Modifier.size(ButtonDefaults.IconSize))
                        Text("${(progress * 100).roundToInt()}%", modifier = Modifier.padding(start = ButtonDefaults.IconSpacing))
                    }
                    LinearWavyProgressIndicator(
                        progress = { progress }, modifier = Modifier.weight(1f),
                        trackColor = scheme.onPrimaryContainer.copy(alpha = 0.16f),
                    )
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun RecentlyRead(recent: List<BookWithPosition>, onRead: (String) -> Unit) {
    Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text("Recently read", style = MaterialTheme.typography.titleLargeEmphasized, modifier = Modifier.padding(top = 4.dp))

        HorizontalMultiBrowseCarousel(
            state = rememberCarouselState { recent.size },
            preferredItemWidth = 152.dp,
            itemSpacing = 8.dp,
            modifier = Modifier.fillMaxWidth().height(208.dp),
        ) { index ->
            val item = recent[index]
            Box(
                Modifier
                    .fillMaxSize()
                    .maskClip(MaterialTheme.shapes.extraLarge)
                    .combinedClickable(onClick = { onRead(item.book.id) }),
            ) {
                Cover(item.book, Modifier.fillMaxSize(), titled = false)
                Box(
                    Modifier.fillMaxSize().background(
                        Brush.verticalGradient(0.45f to Color.Transparent, 1f to Color.Black.copy(alpha = 0.78f)),
                    ),
                )
                Column(Modifier.align(Alignment.BottomStart).padding(14.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(
                        item.book.title, color = Color.White, style = MaterialTheme.typography.titleSmallEmphasized,
                        maxLines = 2, overflow = TextOverflow.Ellipsis,
                    )
                    val progress = (item.progress ?: 0.0).toFloat()
                    LinearProgressIndicator(
                        progress = { progress }, modifier = Modifier.fillMaxWidth().height(4.dp).clip(CircleShape),
                        color = Color.White, trackColor = Color.White.copy(alpha = 0.3f), drawStopIndicator = {},
                    )
                }
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun BookCell(item: BookWithPosition, downloading: Float?, onClick: () -> Unit, onLongClick: () -> Unit, modifier: Modifier = Modifier) {
    val book = item.book
    val scheme = MaterialTheme.colorScheme

    Column(
        modifier.clip(MaterialTheme.shapes.large).combinedClickable(onClick = onClick, onLongClick = onLongClick),
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Box(Modifier.fillMaxWidth().aspectRatio(2f / 3f).clip(MaterialTheme.shapes.large)) {
            Cover(book, Modifier.fillMaxSize())

            if (book.hasNewContent) {
                Surface(
                    color = scheme.tertiaryContainer, contentColor = scheme.onTertiaryContainer, shape = CircleShape,
                    modifier = Modifier.align(Alignment.TopStart).padding(6.dp),
                ) {
                    Text("New", style = MaterialTheme.typography.labelMediumEmphasized, modifier = Modifier.padding(horizontal = 10.dp, vertical = 3.dp))
                }
            }

            if (!book.isDownloaded || downloading != null) {
                Surface(
                    color = scheme.surfaceContainerHighest.copy(alpha = 0.92f), shape = CircleShape,
                    modifier = Modifier.align(Alignment.BottomEnd).padding(6.dp).size(32.dp),
                ) {
                    Box(contentAlignment = Alignment.Center) {
                        when {
                            downloading != null -> CircularWavyProgressIndicator(progress = { downloading }, modifier = Modifier.size(24.dp))
                            book.downloadFailed -> Icon(Icons.Rounded.ErrorOutline, "Download failed", Modifier.size(18.dp), scheme.error)
                            else -> Icon(Icons.Rounded.CloudDownload, "Not on this device", Modifier.size(18.dp))
                        }
                    }
                }
            }

            val progress = item.progress
            if (progress != null && progress > 0.005) {
                LinearProgressIndicator(
                    progress = { progress.toFloat() },
                    modifier = Modifier.align(Alignment.BottomCenter).fillMaxWidth().height(4.dp),
                    gapSize = 0.dp, drawStopIndicator = {},
                )
            }
        }

        Column(Modifier.padding(horizontal = 4.dp).padding(bottom = 4.dp)) {
            Text(book.title, style = MaterialTheme.typography.titleSmallEmphasized, maxLines = 2, overflow = TextOverflow.Ellipsis)
            if (book.authors.isNotEmpty()) {
                Text(
                    book.authorLine, style = MaterialTheme.typography.bodySmall,
                    color = scheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}

@Composable
private fun Notice(message: String, action: String, onAction: () -> Unit) {
    Surface(color = MaterialTheme.colorScheme.errorContainer, shape = MaterialTheme.shapes.extraLarge) {
        Row(Modifier.padding(start = 20.dp, end = 8.dp, top = 12.dp, bottom = 12.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(message, style = MaterialTheme.typography.bodyMedium, modifier = Modifier.weight(1f))
            TextButton(onClick = onAction) { Text(action) }
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun Empty(title: String, detail: String, busy: Boolean) {
    Column(
        Modifier.fillMaxWidth().padding(vertical = 56.dp, horizontal = 24.dp),
        horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        if (busy) {
            androidx.compose.material3.ContainedLoadingIndicator(Modifier.size(72.dp))
            Text("Fetching your shelf…", style = MaterialTheme.typography.titleMediumEmphasized)
        } else {
            Box(
                Modifier.size(112.dp).clip(MaterialShapes.Cookie9Sided.toShape()).background(MaterialTheme.colorScheme.secondaryContainer),
                contentAlignment = Alignment.Center,
            ) {
                Icon(Icons.AutoMirrored.Rounded.MenuBook, null, Modifier.size(48.dp), MaterialTheme.colorScheme.onSecondaryContainer)
            }
            Spacer(Modifier.height(4.dp))
            Text(title, style = MaterialTheme.typography.headlineSmallEmphasized)
            Text(detail, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center)
        }
    }
}
