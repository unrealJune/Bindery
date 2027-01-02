package app.bindery.ui.reader

import android.app.Application
import android.os.Process
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.viewModelScope
import app.bindery.BinderyApp
import app.bindery.data.HighlightRow
import app.bindery.data.PositionRow
import app.bindery.data.ReaderSettings
import app.bindery.epub.Epub
import app.bindery.epub.Passage
import app.bindery.epub.Passages
import app.bindery.epub.SearchHit
import app.bindery.epub.search
import app.bindery.sync.SyncWorker
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.util.UUID

sealed interface ReaderUi {
    data object Loading : ReaderUi
    data class Failed(val message: String) : ReaderUi
    data class Ready(val epub: Epub, val title: String) : ReaderUi
}

/** Where the reader is right now. Pages are this screen's; the rest is the book's. */
data class Place(val spineIndex: Int = 0, val progression: Double = 0.0, val page: Int = 0, val pages: Int = 1)

/** "Show this place": a chapter, how far into it, and optionally an anchor, a search match or a highlight in it. */
data class Jump(val spineIndex: Int, val progression: Double, val anchor: String?, val serial: Int, val find: Find? = null, val highlight: String? = null)

/** A search match to select once its chapter is open. */
data class Find(val query: String, val occurrence: Int, val fallback: Double)

/** Where the reader was before a jump, for the way back. */
data class ReturnPoint(val spineIndex: Int, val progression: Double, val total: Double)

data class SearchState(val query: String = "", val hits: List<SearchHit> = emptyList(), val searching: Boolean = false)

/** A highlight, and the chapter of this file it is in; null when the passage is no longer there. */
data class PlacedHighlight(val row: HighlightRow, val spineIndex: Int?)

class ReaderViewModel(app: Application, saved: SavedStateHandle) : AndroidViewModel(app) {
    private val graph = (app as BinderyApp).graph
    private val bookId: String = checkNotNull(saved["id"])

    private val _ui = MutableStateFlow<ReaderUi>(ReaderUi.Loading)
    val ui: StateFlow<ReaderUi> = _ui.asStateFlow()

    private val _place = MutableStateFlow(Place())
    val place: StateFlow<Place> = _place.asStateFlow()

    private val _jump = MutableStateFlow<Jump?>(null)
    val jump: StateFlow<Jump?> = _jump.asStateFlow()

    /** A later position from another of the person's devices, offered rather than imposed. */
    private val _offer = MutableStateFlow<PositionRow?>(null)
    val offer: StateFlow<PositionRow?> = _offer.asStateFlow()

    private val _highlights = MutableStateFlow<List<PlacedHighlight>>(emptyList())
    val highlights: StateFlow<List<PlacedHighlight>> = _highlights.asStateFlow()

    /** Text is being selected, and the pages are a scroll until that is done. */
    private val _unrolled = MutableStateFlow(false)
    val unrolled: StateFlow<Boolean> = _unrolled.asStateFlow()

    /** Counts the web views lost to the system: each needs a new one in its place. */
    private val _generation = MutableStateFlow(0)
    val generation: StateFlow<Int> = _generation.asStateFlow()

    /** The highlight whose colour and note are being looked at, by id. */
    private val _editing = MutableStateFlow<String?>(null)
    val editing: StateFlow<String?> = _editing.asStateFlow()

    /** Set after any jump — scrubber, contents, a link, a search — until used or read past. */
    private val _returnPoint = MutableStateFlow<ReturnPoint?>(null)
    val returnPoint: StateFlow<ReturnPoint?> = _returnPoint.asStateFlow()

    private val _search = MutableStateFlow(SearchState())
    val search: StateFlow<SearchState> = _search.asStateFlow()

    val settings: StateFlow<ReaderSettings?> =
        graph.prefs.reader.stateIn(viewModelScope, SharingStarted.Eagerly, null)

    private var epub: Epub? = null
    private var serial = 0
    private var moved = false
    private var unsaved: PositionRow? = null
    private var saving: Job? = null
    private var turnsSinceJump = 0
    private var scrubbingFrom: ReturnPoint? = null
    private var previewing: Job? = null
    /** The book has followed the finger somewhere since it took hold. */
    private var previewed = false
    private var searching: Job? = null
    /** The reading going on now, for the diagnostics: how long, and what it took from the battery. */
    private var stretch: ReadingStretch? = null

    init {
        viewModelScope.launch { open() }
    }

    private suspend fun open() {
        val book = graph.db.books().find(bookId)
        val file = graph.files.epub(bookId)

        if (book == null || !file.exists()) {
            _ui.value = ReaderUi.Failed("This book isn't on the device yet.")
            return
        }

        val opened = try {
            withContext(Dispatchers.IO) { Epub.open(file) }
        } catch (e: Exception) {
            _ui.value = ReaderUi.Failed(e.message ?: "This book could not be opened.")
            return
        }

        epub = opened
        graph.db.books().markOpened(bookId, System.currentTimeMillis())

        val stored = graph.db.positions().find(bookId)
        val (index, progression) = stored
            ?.let { opened.resolve(it.href, it.spineIndex, it.progression, it.totalProgression, it.approximate) }
            ?: (0 to 0.0)

        _place.value = Place(index, progression)
        _jump.value = Jump(index, progression, null, ++serial)
        _ui.value = ReaderUi.Ready(opened, book.title)

        viewModelScope.launch { follow(opened) }

        // Asked after the book is on screen: reading never waits for the network.
        viewModelScope.launch { graph.sync.refreshHighlights() }
        viewModelScope.launch { _offer.value = graph.sync.newerElsewhere(bookId) }
    }

    fun onProgress(spineIndex: Int, progression: Double, page: Int, pages: Int, byReader: Boolean) {
        val turned = byReader && !moved && page != _place.value.page
        _place.value = Place(spineIndex, progression, page, pages)

        // Three pages read on from where a jump landed: that is where the reader is now.
        if (turned && _returnPoint.value != null && scrubbingFrom == null) {
            if (++turnsSinceJump >= 3) _returnPoint.value = null
        }

        // A report that only says "the chapter finished laying out" is not reading, and
        // must not stamp the position as newer than the one another device holds.
        if (byReader || moved) {
            stretch?.touch(System.currentTimeMillis(), turned = turned || moved)
            moved = false
            remember(spineIndex, progression)
        }
    }

    fun onUnrolled(on: Boolean) {
        _unrolled.value = on
    }

    /** The web view is gone. The next one opens where the reader is, which is not a move. */
    fun onLost() {
        val here = _place.value
        _unrolled.value = false
        _jump.value = Jump(here.spineIndex, here.progression, null, ++serial)
        _generation.value++
    }

    fun onEdge(direction: Int) {
        val book = epub ?: return
        val next = _place.value.spineIndex + direction
        if (next !in book.spine.indices) return
        go(next, if (direction < 0) 1.0 else 0.0, null)
    }

    fun go(spineIndex: Int, progression: Double, anchor: String?) {
        moved = true
        _jump.value = Jump(spineIndex, progression, anchor, ++serial)
    }

    /** A jump somewhere else in the book, which the way back can undo. */
    fun jump(spineIndex: Int, progression: Double, anchor: String?, find: Find? = null, highlight: String? = null) {
        markReturn()
        moved = true
        _jump.value = Jump(spineIndex, progression, anchor, ++serial, find, highlight)
    }

    /** Here, as the place to come back to — unless a jump is already remembered: the way
     *  back is to where the reader was reading, not to the last stop of a search. */
    private fun markReturn() {
        turnsSinceJump = 0
        if (_returnPoint.value != null) return
        val here = _place.value
        val book = epub ?: return
        _returnPoint.value = ReturnPoint(here.spineIndex, here.progression, book.totalProgression(here.spineIndex, here.progression))
    }

    fun goBack() {
        val point = _returnPoint.value ?: return
        _returnPoint.value = null
        go(point.spineIndex, point.progression, null)
    }

    /** To a fraction of the whole book. */
    fun seek(total: Double) {
        val (index, progression) = epub?.locate(total) ?: return
        jump(index, progression, null)
    }

    // ------------------------------------------------------------ scrubbing, live

    /** The scrubber is held: the book follows the finger from here. */
    fun beginScrub() {
        val here = _place.value
        val book = epub ?: return
        previewed = false
        scrubbingFrom = ReturnPoint(here.spineIndex, here.progression, book.totalProgression(here.spineIndex, here.progression))
    }

    /**
     * Shows the page at `total` while the finger is down. Within the chapter on screen that
     * is at once; another chapter opens when the finger pauses on it, so a sweep across the
     * book does not open every chapter on the way.
     */
    fun preview(total: Double) {
        if (scrubbingFrom == null) return
        val (index, progression) = epub?.locate(total) ?: return
        previewing?.cancel()
        // The chapter asked for last, which may still be opening: it goes there once it is open.
        if (index == (_jump.value?.spineIndex ?: _place.value.spineIndex)) {
            previewed = true
            go(index, progression, null)
            return
        }
        previewing = viewModelScope.launch {
            delay(120)
            previewed = true
            go(index, progression, null)
        }
    }

    /** The finger lifted at `total`, or the touch was lost (null): stay there, or go back. */
    fun endScrub(total: Double?) {
        previewing?.cancel()
        val from = scrubbingFrom ?: return
        scrubbingFrom = null
        val located = total?.takeIf { kotlin.math.abs(it - from.total) > 0.0005 }?.let { epub?.locate(it) }
        if (located == null) {
            if (previewed) go(from.spineIndex, from.progression, null)
            return
        }
        turnsSinceJump = 0
        if (_returnPoint.value == null) _returnPoint.value = from
        go(located.first, located.second, null)
    }

    // ------------------------------------------------------------ search

    fun search(query: String) {
        _search.value = _search.value.copy(query = query)
        searching?.cancel()
        val book = epub
        if (book == null || query.trim().length < 2) {
            _search.value = SearchState(query)
            return
        }
        _search.value = _search.value.copy(searching = true)
        searching = viewModelScope.launch {
            delay(250) // typing
            val hits = withContext(Dispatchers.IO) { book.search(query) }
            _search.value = SearchState(query, hits, searching = false)
        }
    }

    fun show(hit: SearchHit) {
        jump(hit.spineIndex, hit.progression, null, Find(_search.value.query, hit.occurrence, hit.progression))
    }

    // ------------------------------------------------------------------ highlights

    /** Keeps [highlights] current with the database, finding the chapter of each new one once. */
    private suspend fun follow(book: Epub) {
        val places = HashMap<String, Int?>()
        graph.db.highlights().observe(bookId).collect { rows ->
            val unplaced = rows.filter { it.id !in places }
            if (unplaced.isNotEmpty()) {
                places += withContext(Dispatchers.IO) {
                    runCatching {
                        Passages.place(unplaced.map { Passage(it.id, it.text, it.href, it.spineIndex, it.progression, it.totalProgression) }, book)
                    }.getOrDefault(emptyMap())
                }
            }
            _highlights.value = rows.map { PlacedHighlight(it, places[it.id]) }
                .sortedWith(compareBy({ it.spineIndex ?: it.row.spineIndex }, { it.row.progression }, { it.row.createdAt }))
        }
    }

    fun highlight(spineIndex: Int, selection: Selection, withNote: Boolean) {
        val book = epub ?: return
        val item = book.spine.getOrNull(spineIndex) ?: return
        val now = System.currentTimeMillis()
        val row = HighlightRow(
            id = UUID.randomUUID().toString(),
            bookId = bookId,
            text = selection.text,
            note = null,
            color = settings.value?.highlightColor ?: HIGHLIGHT_COLORS.first(),
            before = selection.before?.takeIf { it.isNotBlank() },
            after = selection.after?.takeIf { it.isNotBlank() },
            href = item.href,
            spineIndex = spineIndex,
            progression = selection.progression.coerceIn(0.0, 1.0),
            totalProgression = book.totalProgression(spineIndex, selection.progression),
            chapter = book.chapterTitle(spineIndex)?.take(300),
            createdAt = now,
            modifiedAt = now,
        )
        viewModelScope.launch {
            graph.db.highlights().upsert(row)
            sendSoon()
            if (withNote) _editing.value = row.id
        }
    }

    fun edit(id: String?) {
        _editing.value = id
    }

    /** One change at a time, in order: closing the editor saves, and must not undo a delete. */
    private val changing = Mutex()

    /** Outlives the screen: closing the book right after typing must not lose the note. */
    fun change(id: String, color: String, note: String) {
        graph.scope.launch {
            changing.withLock {
                val row = graph.db.highlights().find(id)?.takeUnless { it.deleted } ?: return@withLock
                val written = note.trim().ifEmpty { null }
                if (row.color == color && row.note == written) return@withLock
                graph.db.highlights().upsert(row.copy(color = color, note = written, modifiedAt = after(row), dirty = true))
                sendSoon()
            }
        }
    }

    fun chooseColor(color: String) {
        settings.value?.let { update(it.copy(highlightColor = color)) }
    }

    fun delete(id: String) {
        _editing.value = null
        graph.scope.launch {
            changing.withLock {
                val row = graph.db.highlights().find(id) ?: return@withLock
                graph.db.highlights().upsert(row.copy(deleted = true, modifiedAt = after(row), dirty = true))
                sendSoon()
            }
        }
    }

    private var sending: Job? = null

    /** What was just marked or written goes to the server now, not when the book is closed. */
    private fun sendSoon() {
        sending?.cancel()
        sending = graph.scope.launch {
            delay(1500)
            // Its own job: the next change cancels the wait, never a request on its way.
            graph.scope.launch { graph.sync.pushReading() }
        }
    }

    /** Now, or just after the last change when that came from a device whose clock is ahead. */
    private fun after(row: HighlightRow) = maxOf(System.currentTimeMillis(), row.modifiedAt + 1)

    fun show(highlight: PlacedHighlight) {
        val index = highlight.spineIndex ?: return
        jump(index, highlight.row.progression, null, highlight = highlight.row.id)
    }

    fun acceptOffer() {
        val offered = _offer.value ?: return
        val book = epub ?: return
        _offer.value = null
        val (index, progression) = book.resolve(
            offered.href, offered.spineIndex, offered.progression, offered.totalProgression, offered.approximate,
        )
        jump(index, progression, null)
    }

    fun dismissOffer() {
        _offer.value = null
    }

    fun update(settings: ReaderSettings) {
        viewModelScope.launch { graph.prefs.update(settings) }
    }

    private fun remember(spineIndex: Int, progression: Double) {
        val book = epub ?: return
        val item = book.spine.getOrNull(spineIndex) ?: return

        unsaved = PositionRow(
            bookId = bookId,
            href = item.href,
            spineIndex = spineIndex,
            progression = progression,
            totalProgression = book.totalProgression(spineIndex, progression),
            readAt = System.currentTimeMillis(),
            dirty = true,
        )

        // Page turns come in bursts; one write after the burst is plenty.
        saving?.cancel()
        saving = viewModelScope.launch {
            delay(600)
            write()
        }
    }

    private suspend fun write() {
        val row = unsaved ?: return
        unsaved = null
        graph.db.positions().upsert(row)
    }

    /** The book is on the screen. */
    fun started() {
        if (stretch == null) stretch = ReadingStretch.begin(getApplication())
    }

    /** The book has left the screen: it was closed, the app was left, or the screen went off. */
    fun stopped() {
        endStretch()
        flush()
    }

    private fun endStretch() {
        val stretch = stretch ?: return
        this.stretch = null
        val context = getApplication<Application>()
        val event = stretch.ended(
            System.currentTimeMillis(), Power.now(context), Process.getElapsedCpuTime(),
            "page_turn" to settings.value?.let { if (it.paginated) "slide" else "scroll" },
            "theme" to settings.value?.theme?.name?.lowercase(),
            "keep_screen_on" to settings.value?.keepScreenOn,
            *ReadingStretch.surroundings(context),
        ) ?: return
        graph.scope.launch { graph.diagnostics.record(listOf(event)) }
    }

    /** The reader is leaving — the screen, or the app. Save now and send it on its way. */
    fun flush() {
        saving?.cancel()
        graph.scope.launch {
            write()
            graph.sync.pushReading()
            // Whatever could not be sent (offline, mostly) goes when there is a network.
            if (graph.db.positions().dirty().isNotEmpty() || graph.db.highlights().dirty().isNotEmpty()) SyncWorker.soon(getApplication())
        }
    }

    override fun onCleared() {
        endStretch()
        flush()
        epub?.close()
    }
}
