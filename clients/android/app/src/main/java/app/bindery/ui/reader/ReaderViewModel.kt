package app.bindery.ui.reader

import android.app.Application
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.viewModelScope
import app.bindery.BinderyApp
import app.bindery.data.PositionRow
import app.bindery.data.ReaderSettings
import app.bindery.epub.Epub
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
import kotlinx.coroutines.withContext

sealed interface ReaderUi {
    data object Loading : ReaderUi
    data class Failed(val message: String) : ReaderUi
    data class Ready(val epub: Epub, val title: String) : ReaderUi
}

/** Where the reader is right now. Pages are this screen's; the rest is the book's. */
data class Place(val spineIndex: Int = 0, val progression: Double = 0.0, val page: Int = 0, val pages: Int = 1)

/** "Show this place": a chapter, how far into it, and optionally an anchor within it. */
data class Jump(val spineIndex: Int, val progression: Double, val anchor: String?, val serial: Int)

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

    val settings: StateFlow<ReaderSettings?> =
        graph.prefs.reader.stateIn(viewModelScope, SharingStarted.Eagerly, null)

    private var epub: Epub? = null
    private var serial = 0
    private var moved = false
    private var unsaved: PositionRow? = null
    private var saving: Job? = null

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

        // Asked after the book is on screen: reading never waits for the network.
        viewModelScope.launch { _offer.value = graph.sync.newerElsewhere(bookId) }
    }

    fun onProgress(spineIndex: Int, progression: Double, page: Int, pages: Int, byReader: Boolean) {
        _place.value = Place(spineIndex, progression, page, pages)

        // A report that only says "the chapter finished laying out" is not reading, and
        // must not stamp the position as newer than the one another device holds.
        if (byReader || moved) {
            moved = false
            remember(spineIndex, progression)
        }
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

    /** To a fraction of the whole book — the slider. */
    fun seek(total: Double) {
        val (index, progression) = epub?.locate(total) ?: return
        go(index, progression, null)
    }

    fun acceptOffer() {
        val offered = _offer.value ?: return
        val book = epub ?: return
        _offer.value = null
        val (index, progression) = book.resolve(
            offered.href, offered.spineIndex, offered.progression, offered.totalProgression, offered.approximate,
        )
        go(index, progression, null)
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

    /** The reader is leaving — the screen, or the app. Save now and send it on its way. */
    fun flush() {
        saving?.cancel()
        graph.scope.launch {
            write()
            graph.sync.pushPositions()
            // Whatever could not be sent (offline, mostly) goes when there is a network.
            if (graph.db.positions().dirty().isNotEmpty()) SyncWorker.soon(getApplication())
        }
    }

    override fun onCleared() {
        flush()
        epub?.close()
    }
}
