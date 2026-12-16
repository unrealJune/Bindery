package app.bindery.ui.reader

import android.content.Intent
import android.net.Uri
import android.widget.Toast
import androidx.activity.compose.LocalActivity
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.displayCutout
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.systemBarsIgnoringVisibility
import androidx.compose.foundation.layout.union
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.automirrored.rounded.FormatListBulleted
import androidx.compose.material.icons.rounded.Add
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.Remove
import androidx.compose.material.icons.rounded.SkipNext
import androidx.compose.material.icons.rounded.SkipPrevious
import androidx.compose.material.icons.rounded.TextFields
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.HorizontalFloatingToolbar
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.FilledIconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.foundation.layout.BoxScope
import app.bindery.ui.ConnectedChoice
import app.bindery.ui.GroupToggle
import app.bindery.ui.ListGroup
import androidx.compose.material3.Slider
import androidx.compose.material3.Snackbar
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.ToggleButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import app.bindery.MainActivity
import app.bindery.data.ReaderFont
import app.bindery.data.ReaderSettings
import app.bindery.data.ReaderTheme
import app.bindery.epub.Epub
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.automirrored.rounded.KeyboardArrowRight
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.ExpandMore
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material.icons.rounded.Search
import androidx.compose.material3.OutlinedTextField
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import app.bindery.epub.SearchHit
import app.bindery.epub.TocEntry
import app.bindery.epub.TocNode
import app.bindery.epub.tocAncestors
import app.bindery.epub.tocTree
import app.bindery.ui.theme.ReaderPalette
import app.bindery.ui.theme.readerPalette
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlin.math.roundToInt

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun ReaderScreen(onBack: () -> Unit, model: ReaderViewModel = viewModel()) {
    val ui by model.ui.collectAsStateWithLifecycle()
    val settings by model.settings.collectAsStateWithLifecycle()

    when (val state = ui) {
        ReaderUi.Loading -> Box(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.surface), Alignment.Center) {
            LoadingIndicator(Modifier.size(64.dp))
        }

        is ReaderUi.Failed -> Box(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.surface).padding(32.dp), Alignment.Center) {
            Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(16.dp)) {
                Text(state.message, style = MaterialTheme.typography.titleMedium)
                Button(onClick = onBack) { Text("Back to the shelf") }
            }
        }

        is ReaderUi.Ready -> settings?.let { Reading(state, it, model, onBack) }
    }
}

private fun Color.css(): String = "#%06X".format(toArgb() and 0xFFFFFF)

@OptIn(ExperimentalLayoutApi::class, ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun Reading(state: ReaderUi.Ready, settings: ReaderSettings, model: ReaderViewModel, onBack: () -> Unit) {
    val context = LocalContext.current
    val activity = LocalActivity.current
    val density = LocalDensity.current
    val epub = state.epub

    val place by model.place.collectAsStateWithLifecycle()
    val jump by model.jump.collectAsStateWithLifecycle()
    val offer by model.offer.collectAsStateWithLifecycle()
    val highlights by model.highlights.collectAsStateWithLifecycle()
    val editing by model.editing.collectAsStateWithLifecycle()
    val returnPoint by model.returnPoint.collectAsStateWithLifecycle()
    val search by model.search.collectAsStateWithLifecycle()
    val unrolled by model.unrolled.collectAsStateWithLifecycle()
    val generation by model.generation.collectAsStateWithLifecycle()

    var chrome by rememberSaveable { mutableStateOf(false) }
    var showContents by rememberSaveable { mutableStateOf(false) }
    var showSettings by rememberSaveable { mutableStateOf(false) }

    val palette = readerPalette(settings.theme, MaterialTheme.colorScheme, isSystemInDarkTheme())

    // The page keeps clear of the status bar and the gesture bar whether or not they are
    // showing, so toggling the controls never reflows the text under the reader's eyes.
    val bars = WindowInsets.systemBarsIgnoringVisibility.union(WindowInsets.displayCutout)
    val top = with(density) { bars.getTop(density).toDp().value } + 20f
    val barsBottom = with(density) { bars.getBottom(density).toDp() }
    // Room for the foot ("2 of 4 · 52%" and its hairline) under the text.
    val bottom = barsBottom.value + 44f
    val side = with(density) {
        maxOf(bars.getLeft(density, LocalLayoutDirection.current), bars.getRight(density, LocalLayoutDirection.current)).toDp().value
    }

    val script = remember(settings, palette, top, bottom, side) {
        buildJsonObject {
            put("paged", settings.paginated)
            put("bg", palette.background.css())
            put("fg", palette.text.css())
            put("link", palette.link.css())
            put("selection", palette.link.copy(alpha = 0.3f).let { "rgba(${(it.red * 255).toInt()},${(it.green * 255).toInt()},${(it.blue * 255).toInt()},0.3)" })
            put("margin", settings.margin + side)
            put("top", top)
            put("bottom", bottom)
            put("justify", settings.justify)
            put("hyphenate", settings.hyphenate)
            put("bold", settings.bold)
            put("letterSpacing", settings.letterSpacing)
            put("wordSpacing", settings.wordSpacing)
            put("paragraphSpacing", settings.paragraphSpacing)
            put("paragraphIndent", settings.paragraphIndent)
            put("lineHeight", settings.lineHeight)
            put(
                "font",
                when (settings.font) {
                    ReaderFont.PUBLISHER -> ""
                    ReaderFont.SERIF -> "serif"
                    ReaderFont.SANS -> "sans-serif"
                },
            )
        }
    }

    val currentModel by rememberUpdatedState(model)
    val controller = remember(epub, generation) {
        ReaderController(
            context, epub,
            object : ReaderEvents {
                override fun onProgress(spineIndex: Int, progression: Double, page: Int, pages: Int, byReader: Boolean) =
                    currentModel.onProgress(spineIndex, progression, page, pages, byReader)

                override fun onEdge(direction: Int) = currentModel.onEdge(direction)
                override fun onTap() { chrome = !chrome }
                override fun onInternalLink(spineIndex: Int, fragment: String?) = currentModel.jump(spineIndex, 0.0, fragment)

                override fun onUnrolled(on: Boolean) = currentModel.onUnrolled(on)
                override fun onLost() = currentModel.onLost()

                override fun onHighlight(id: String) = currentModel.edit(id)

                override fun onSelection(spineIndex: Int, selection: Selection, withNote: Boolean) {
                    // The contract's limit; cutting a passage short would quietly lose its end.
                    if (selection.text.length > 8191) {
                        Toast.makeText(context, "That's too much to highlight at once.", Toast.LENGTH_SHORT).show()
                    } else {
                        currentModel.highlight(spineIndex, selection, withNote)
                    }
                }

                override fun onExternalLink(url: String) {
                    runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) }
                }
            },
        )
    }

    DisposableEffect(controller) { onDispose { controller.destroy() } }

    // Before the jump below, so the first chapter loads with its highlights when they are known.
    LaunchedEffect(controller, highlights) { controller.setMarks(marksByChapter(highlights)) }

    // Settings first, then the chapter: a chapter reads its settings as it loads.
    LaunchedEffect(controller, script, settings.textScale) {
        controller.apply(script, settings.textScale, palette.background.toArgb())
    }

    LaunchedEffect(controller, jump) {
        val target = jump ?: return@LaunchedEffect
        val find = target.find
        when {
            target.spineIndex != controller.spineIndex || target.anchor != null -> {
                controller.apply(script, settings.textScale, palette.background.toArgb())
                controller.load(target.spineIndex, target.progression, target.anchor, target.highlight, find)
            }
            find != null -> controller.find(find)
            target.highlight != null -> controller.mark(target.highlight, target.progression)
            else -> controller.goTo(target.progression)
        }
    }

    LifecycleEventEffect(Lifecycle.Event.ON_STOP) { model.flush() }

    // Immersive while reading; the bars come back with the controls.
    val window = activity?.window
    DisposableEffect(window, chrome, palette.dark) {
        val insets = window?.let { WindowCompat.getInsetsController(it, it.decorView) }
        insets?.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        if (chrome) insets?.show(WindowInsetsCompat.Type.systemBars()) else insets?.hide(WindowInsetsCompat.Type.systemBars())
        onDispose { }
    }
    DisposableEffect(window) {
        onDispose {
            window?.let { WindowCompat.getInsetsController(it, it.decorView).show(WindowInsetsCompat.Type.systemBars()) }
        }
    }

    DisposableEffect(controller, settings.keepScreenOn) {
        controller.view.keepScreenOn = settings.keepScreenOn
        onDispose { controller.view.keepScreenOn = false }
    }

    DisposableEffect(controller, settings.volumeKeys) {
        val main = activity as? MainActivity
        main?.volumeKeys = if (settings.volumeKeys) { down -> if (down) controller.next() else controller.previous() } else null
        onDispose { main?.volumeKeys = null }
    }

    val total = epub.totalProgression(place.spineIndex, place.progression)
    val chapter = epub.chapterTitle(place.spineIndex)

    Box(Modifier.fillMaxSize().background(palette.background)) {
        key(controller) { AndroidView(factory = { controller.view }, modifier = Modifier.fillMaxSize()) }

        // Always there, never loud: how far through the book this is. Held, it scrubs. Only
        // while selecting is it away: the text runs under it then, and there are no pages.
        if (!unrolled) ReaderFoot(
            total = total,
            page = place.page,
            pages = place.pages,
            paged = settings.paginated,
            color = palette.text,
            link = palette.link,
            returnTo = returnPoint?.total,
            chapterAt = { at -> epub.locate(at).first.let { epub.chapterTitle(it) ?: "Section ${it + 1} of ${epub.spine.size}" } },
            chapters = epub.chapterStarts,
            onTap = { chrome = !chrome },
            onBack = model::goBack,
            onScrubStart = model::beginScrub,
            onScrub = model::preview,
            onScrubEnd = model::endScrub,
            onSeek = model::seek,
            modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = barsBottom),
        )

        ReaderChrome(
            visible = chrome,
            title = state.title,
            chapter = chapter,
            canGoBack = place.spineIndex > 0,
            canGoForward = place.spineIndex < epub.spine.lastIndex,
            offer = offer?.let { "${it.deviceName ?: "Another device"} is at ${(it.totalProgression * 100).roundToInt()}%" },
            onBack = onBack,
            onChapter = model::onEdge,
            onContents = { showContents = true },
            onText = { showSettings = true },
            onAcceptOffer = model::acceptOffer,
            onDismissOffer = model::dismissOffer,
        )

        // An offer made while the controls are hidden still deserves to be seen.
        if (!chrome) {
            offer?.let { offered ->
                Snackbar(
                    modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = barsBottom + 48.dp).padding(16.dp),
                    action = { OfferButton("Jump there", model::acceptOffer) },
                    dismissAction = { OfferButton("Stay", model::dismissOffer) },
                ) {
                    Text("${offered.deviceName ?: "Another device"} is at ${(offered.totalProgression * 100).roundToInt()}%")
                }
            }
        }
    }

    if (showContents) {
        Contents(
            epub, place.spineIndex, search, highlights, onSearch = model::search, onDismiss = { showContents = false },
            onHighlight = { highlight ->
                showContents = false
                if (highlight.spineIndex == null) {
                    model.edit(highlight.row.id)
                } else {
                    chrome = false
                    model.show(highlight)
                }
            },
            onHit = { hit ->
                showContents = false
                chrome = false
                model.show(hit)
            },
        ) { entry ->
            showContents = false
            chrome = false
            model.jump(entry.spineIndex, 0.0, entry.fragment)
        }
    }

    highlights.firstOrNull { it.row.id == editing }?.let { open ->
        ModalBottomSheet(onDismissRequest = { model.edit(null) }, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
            HighlightEditor(
                open.row,
                onChange = { color, note ->
                    if (color != open.row.color) model.chooseColor(color)
                    model.change(open.row.id, color, note)
                },
                onDelete = { model.delete(open.row.id) },
            )
        }
    }

    if (showSettings) {
        ModalBottomSheet(onDismissRequest = { showSettings = false }, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
            TextSettings(settings, palette, model::update)
        }
    }
}

/** The controls over the page: where you are, and the few things worth reaching for. */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun BoxScope.ReaderChrome(
    visible: Boolean,
    title: String,
    chapter: String?,
    canGoBack: Boolean,
    canGoForward: Boolean,
    offer: String?,
    onBack: () -> Unit,
    onChapter: (Int) -> Unit,
    onContents: () -> Unit,
    onText: () -> Unit,
    onAcceptOffer: () -> Unit,
    onDismissOffer: () -> Unit,
) {
    val scheme = MaterialTheme.colorScheme
    val spatial = MaterialTheme.motionScheme.defaultSpatialSpec<androidx.compose.ui.unit.IntOffset>()
    val effects = MaterialTheme.motionScheme.defaultEffectsSpec<Float>()

    AnimatedVisibility(
        visible, Modifier.align(Alignment.TopCenter),
        enter = slideInVertically(spatial) { -it } + fadeIn(effects), exit = slideOutVertically(spatial) { -it } + fadeOut(effects),
    ) {
        TopAppBar(
            title = { Text(title, maxLines = 1, overflow = TextOverflow.Ellipsis) },
            subtitle = { if (chapter != null) Text(chapter, maxLines = 1, overflow = TextOverflow.Ellipsis) },
            navigationIcon = { IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Rounded.ArrowBack, "Back to the shelf") } },
            colors = TopAppBarDefaults.topAppBarColors(containerColor = scheme.surfaceContainer),
        )
    }

    AnimatedVisibility(
        visible, Modifier.align(Alignment.BottomCenter),
        enter = slideInVertically(spatial) { it } + fadeIn(effects), exit = slideOutVertically(spatial) { it } + fadeOut(effects),
    ) {
        Column(
            // Above the foot, which stays where it is: the position is the foot's to show.
            Modifier.fillMaxWidth().navigationBarsPadding().padding(horizontal = 16.dp).padding(top = 12.dp, bottom = 52.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            if (offer != null) {
                Snackbar(
                    action = { OfferButton("Jump there", onAcceptOffer) },
                    dismissAction = { OfferButton("Stay", onDismissOffer) },
                ) { Text(offer) }
            }

            // One emphasized action, the rest even: contents is what people reach for.
            HorizontalFloatingToolbar(expanded = true) {
                IconButton(onClick = { onChapter(-1) }, enabled = canGoBack) { Icon(Icons.Rounded.SkipPrevious, "Previous chapter") }
                FilledIconButton(
                    onClick = onContents,
                    modifier = Modifier.width(IconButtonDefaults.smallContainerSize(IconButtonDefaults.IconButtonWidthOption.Wide).width),
                ) {
                    Icon(Icons.AutoMirrored.Rounded.FormatListBulleted, "Contents")
                }
                IconButton(onClick = onText) { Icon(Icons.Rounded.TextFields, "Text and theme") }
                IconButton(onClick = { onChapter(1) }, enabled = canGoForward) { Icon(Icons.Rounded.SkipNext, "Next chapter") }
            }

        }
    }
}

/**
 * The book's contents, nested as the book nests them — the part you are in opened, your
 * entry marked — and a search of the whole book above them.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun Contents(
    epub: Epub,
    spineIndex: Int,
    search: SearchState,
    highlights: List<PlacedHighlight>,
    onSearch: (String) -> Unit,
    onDismiss: () -> Unit,
    onHighlight: (PlacedHighlight) -> Unit,
    onHit: (SearchHit) -> Unit,
    onPick: (TocEntry) -> Unit,
) {
    val current = epub.tocIndexAt(spineIndex)
    val tree = remember(epub) { epub.tocTree }
    val open = remember(epub) { mutableStateListOf<Int>().apply { addAll(epub.tocAncestors(current)) } }
    val rows = remember(tree, open.toList()) { flatten(tree, open.toSet()) }
    val list = rememberLazyListState(initialFirstVisibleItemIndex = (rows.indexOfFirst { it.node.index == current } - 2).coerceAtLeast(0))
    var marked by rememberSaveable { mutableStateOf(false) }
    val searching = search.query.trim().length >= 2

    ModalBottomSheet(onDismissRequest = onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Text("Contents", style = MaterialTheme.typography.headlineSmallEmphasized, modifier = Modifier.padding(horizontal = 24.dp, vertical = 8.dp))

        OutlinedTextField(
            value = search.query,
            onValueChange = onSearch,
            placeholder = { Text("Search this book") },
            leadingIcon = { Icon(Icons.Rounded.Search, null) },
            trailingIcon = {
                if (search.query.isNotEmpty()) IconButton(onClick = { onSearch("") }) { Icon(Icons.Rounded.Close, "Clear the search") }
            },
            singleLine = true,
            shape = CircleShape,
            modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp),
        )

        if (searching) {
            SearchResults(epub, search, onHit)
            return@ModalBottomSheet
        }

        ConnectedChoice(
            listOf(false to "Contents", true to "Highlights"), marked, { marked = it },
            Modifier.padding(horizontal = 24.dp, vertical = 8.dp),
        )

        if (marked) {
            HighlightList(highlights, onHighlight)
            return@ModalBottomSheet
        }

        if (epub.toc.isEmpty()) {
            Text(
                "This book has no table of contents.",
                color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(24.dp),
            )
        }

        LazyColumn(state = list, modifier = Modifier.fillMaxWidth()) {
            items(rows, key = { it.node.index }) { row ->
                val entry = row.node.entry
                val here = row.node.index == current
                val nested = row.node.children.isNotEmpty()
                val expanded = row.node.index in open
                ListItem(
                    headlineContent = {
                        Text(
                            entry.title, maxLines = 2, overflow = TextOverflow.Ellipsis,
                            fontWeight = if (here) FontWeight.Bold else FontWeight.Normal,
                        )
                    },
                    leadingContent = if (nested) {
                        {
                            IconButton(onClick = { if (expanded) open.remove(row.node.index) else open.add(row.node.index) }) {
                                Icon(
                                    if (expanded) Icons.Rounded.ExpandMore else Icons.AutoMirrored.Rounded.KeyboardArrowRight,
                                    if (expanded) "Fold ${entry.title}" else "Unfold ${entry.title}",
                                )
                            }
                        }
                    } else null,
                    trailingContent = {
                        Text("${(epub.spine[entry.spineIndex].start * 100).roundToInt()}%", style = MaterialTheme.typography.labelMedium)
                    },
                    colors = ListItemDefaults.colors(
                        containerColor = if (here) MaterialTheme.colorScheme.secondaryContainer else Color.Transparent,
                    ),
                    modifier = Modifier
                        .padding(start = (12 + row.depth * 20 + if (nested) 0 else 8).dp, end = 12.dp)
                        .clip(MaterialTheme.shapes.large)
                        .clickable { onPick(entry) },
                )
            }
        }
    }
}

private data class ContentsRow(val node: TocNode, val depth: Int)

/** The rows on show: every top-level entry, and the children of the opened ones. */
private fun flatten(nodes: List<TocNode>, open: Set<Int>, depth: Int = 0): List<ContentsRow> =
    nodes.flatMap { node ->
        listOf(ContentsRow(node, depth)) + if (node.index in open) flatten(node.children, open, depth + 1) else emptyList()
    }

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun SearchResults(epub: Epub, search: SearchState, onHit: (SearchHit) -> Unit) {
    val scheme = MaterialTheme.colorScheme
    val needle = search.query.trim().lowercase()
    // Chapters whose title matches come first: often that is what was meant.
    val chapters = remember(epub, needle) { epub.toc.filter { it.title.lowercase().contains(needle) } }

    when {
        search.searching && search.hits.isEmpty() -> Box(Modifier.fillMaxWidth().padding(32.dp), Alignment.Center) {
            LoadingIndicator(Modifier.size(40.dp))
        }
        search.hits.isEmpty() && chapters.isEmpty() -> Text(
            "Nothing in this book matches “${search.query.trim()}”.",
            color = scheme.onSurfaceVariant, modifier = Modifier.padding(24.dp),
        )
        else -> LazyColumn(Modifier.fillMaxWidth()) {
            if (chapters.isNotEmpty()) {
                item { ResultsHeader("Chapters") }
                items(chapters) { entry ->
                    ListItem(
                        headlineContent = { Text(entry.title, maxLines = 2, overflow = TextOverflow.Ellipsis) },
                        modifier = Modifier.padding(horizontal = 12.dp).clip(MaterialTheme.shapes.large).clickable {
                            onHit(SearchHit(entry.spineIndex, Int.MAX_VALUE, 0.0, entry.title, IntRange.EMPTY))
                        },
                    )
                }
            }
            if (search.hits.isNotEmpty()) {
                item { ResultsHeader(if (search.hits.size >= 500) "500+ matches" else "${search.hits.size} ${if (search.hits.size == 1) "match" else "matches"}") }
                items(search.hits, key = { it.id }) { hit ->
                    ListItem(
                        overlineContent = { Text(epub.chapterTitle(hit.spineIndex) ?: "Section ${hit.spineIndex + 1}", maxLines = 1, overflow = TextOverflow.Ellipsis) },
                        headlineContent = {
                            Text(
                                buildAnnotatedString {
                                    append(hit.snippet)
                                    if (!hit.match.isEmpty()) addStyle(
                                        SpanStyle(fontWeight = FontWeight.Bold, background = scheme.primaryContainer, color = scheme.onPrimaryContainer),
                                        hit.match.first, hit.match.last + 1,
                                    )
                                },
                                maxLines = 3, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.bodyMedium,
                            )
                        },
                        modifier = Modifier.padding(horizontal = 12.dp).clip(MaterialTheme.shapes.large).clickable { onHit(hit) },
                    )
                }
            }
        }
    }
}

@Composable
private fun ResultsHeader(text: String) {
    Text(
        text, style = MaterialTheme.typography.titleSmallEmphasized, color = MaterialTheme.colorScheme.primary,
        modifier = Modifier.padding(horizontal = 24.dp, vertical = 8.dp),
    )
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun TextSettings(settings: ReaderSettings, palette: ReaderPalette, update: (ReaderSettings) -> Unit) {
    val scheme = MaterialTheme.colorScheme
    val dark = isSystemInDarkTheme()

    Column(
        Modifier.verticalScroll(rememberScrollState()).padding(horizontal = 24.dp).padding(bottom = 24.dp),
        verticalArrangement = Arrangement.spacedBy(20.dp),
    ) {
        Section("Theme") {
            Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                ReaderTheme.entries.forEach { theme ->
                    val swatch = readerPalette(theme, scheme, dark)
                    val selected = settings.theme == theme
                    Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Box(
                            Modifier
                                .size(52.dp)
                                .clip(if (selected) MaterialTheme.shapes.large else CircleShape)
                                .background(swatch.background)
                                .border(
                                    if (selected) 3.dp else 1.dp,
                                    if (selected) scheme.primary else scheme.outlineVariant,
                                    if (selected) MaterialTheme.shapes.large else CircleShape,
                                )
                                .clickable { update(settings.copy(theme = theme)) }
                                .semantics { contentDescription = theme.label },
                            contentAlignment = Alignment.Center,
                        ) {
                            if (selected) Icon(Icons.Rounded.Check, null, tint = swatch.text)
                            else Text("Aa", color = swatch.text, style = MaterialTheme.typography.labelLarge)
                        }
                        Text(theme.label, style = MaterialTheme.typography.labelSmall)
                    }
                }
            }
        }

        Section("Typeface") {
            ConnectedChoice(
                listOf(ReaderFont.PUBLISHER to "Book's own", ReaderFont.SERIF to "Serif", ReaderFont.SANS to "Sans"),
                settings.font, { update(settings.copy(font = it)) },
            )
        }

        Section("Text size") {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(16.dp)) {
                FilledTonalIconButton(
                    onClick = { update(settings.copy(textScale = (settings.textScale - 10).coerceAtLeast(60))) },
                    enabled = settings.textScale > 60,
                ) { Icon(Icons.Rounded.Remove, "Smaller text") }
                Text("${settings.textScale}%", style = MaterialTheme.typography.headlineSmallEmphasized, textAlign = androidx.compose.ui.text.style.TextAlign.Center, modifier = Modifier.weight(1f))
                FilledTonalIconButton(
                    onClick = { update(settings.copy(textScale = (settings.textScale + 10).coerceAtMost(250))) },
                    enabled = settings.textScale < 250,
                ) { Icon(Icons.Rounded.Add, "Larger text") }
            }
        }

        // The spacing controls other readers offer (Apple Books, Kobo, KOReader, Moon+): each
        // starts at the book's own value and can go back to it.
        Section("Layout") {
            Spacing("Line spacing", settings.lineHeight.takeIf { it > 0f }, 1.0f..2.4f, 1.5f, { "%.1f×".format(it) }) {
                update(settings.copy(lineHeight = it ?: 0f))
            }
            Spacing("Character spacing", settings.letterSpacing, -0.05f..0.15f, 0.02f, { "%+.2f".format(it) }) {
                update(settings.copy(letterSpacing = it))
            }
            Spacing("Word spacing", settings.wordSpacing, -0.1f..0.5f, 0.1f, { "%+.2f".format(it) }) {
                update(settings.copy(wordSpacing = it))
            }
            Spacing("Paragraph spacing", settings.paragraphSpacing, 0f..2f, 0.6f, { "%.1f".format(it) }) {
                update(settings.copy(paragraphSpacing = it))
            }
            Spacing("First-line indent", settings.paragraphIndent, 0f..3f, 1.5f, { "%.1f".format(it) }) {
                update(settings.copy(paragraphIndent = it))
            }
        }

        Section("Margins") {
            var margin by remember(settings.margin) { mutableFloatStateOf(settings.margin.toFloat()) }
            Slider(
                value = margin, onValueChange = { margin = it },
                onValueChangeFinished = { update(settings.copy(margin = margin.roundToInt())) },
                valueRange = 8f..56f,
                modifier = Modifier.semantics { contentDescription = "Side margins" },
            )
        }

        ListGroup(null) {
            GroupToggle(0, 7, "Turn pages", "Off scrolls each chapter as one long page", settings.paginated) { update(settings.copy(paginated = it)) }
            GroupToggle(1, 7, "Bold text", null, settings.bold) { update(settings.copy(bold = it)) }
            GroupToggle(2, 7, "Justify text", null, settings.justify) { update(settings.copy(justify = it)) }
            GroupToggle(3, 7, "Hyphenation", "Breaks long words at the ends of lines", settings.hyphenate) { update(settings.copy(hyphenate = it)) }
            GroupToggle(4, 7, "Keep the screen on", null, settings.keepScreenOn) { update(settings.copy(keepScreenOn = it)) }
            GroupToggle(5, 7, "Volume buttons turn pages", null, settings.volumeKeys) { update(settings.copy(volumeKeys = it)) }
            GroupToggle(6, 7, "Use the book's layout", "Its own typeface and spacing", settings.usesBookLayout) {
                if (it) update(settings.bookLayout())
            }
        }

        Spacer(Modifier.height(8.dp))
    }
}

private val ReaderTheme.label: String
    get() = when (this) {
        ReaderTheme.SYSTEM -> "Auto"
        ReaderTheme.LIGHT -> "Light"
        ReaderTheme.SEPIA -> "Sepia"
        ReaderTheme.DARK -> "Dark"
        ReaderTheme.BLACK -> "Black"
    }

/**
 * One spacing: a slider that starts at the book's own value (`value` null) until moved,
 * and a way back to it.
 */
@Composable
private fun Spacing(
    label: String,
    value: Float?,
    range: ClosedFloatingPointRange<Float>,
    start: Float,
    format: (Float) -> String,
    set: (Float?) -> Unit,
) {
    var shown by remember(value) { mutableFloatStateOf(value ?: start) }
    Column {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(label, style = MaterialTheme.typography.bodyLarge, modifier = Modifier.weight(1f))
            Text(
                if (value == null) "Book's" else format(shown),
                style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            IconButton(onClick = { set(null) }, enabled = value != null) { Icon(Icons.Rounded.Refresh, "Use the book's $label") }
        }
        Slider(
            value = shown, onValueChange = { shown = it },
            onValueChangeFinished = { set((shown * 100).roundToInt() / 100f) },
            valueRange = range,
            modifier = Modifier.semantics { contentDescription = label },
        )
    }
}

@Composable
private fun Section(title: String, content: @Composable () -> Unit) {
    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
        Text(title, style = MaterialTheme.typography.titleSmallEmphasized, color = MaterialTheme.colorScheme.primary)
        content()
    }
}

/** A snackbar sits on the inverse surface, so its actions take the inverse primary. */
@Composable
private fun OfferButton(label: String, onClick: () -> Unit) {
    TextButton(onClick = onClick, colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.inversePrimary)) { Text(label) }
}
