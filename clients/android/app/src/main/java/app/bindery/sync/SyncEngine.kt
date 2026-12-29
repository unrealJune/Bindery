package app.bindery.sync

import android.content.Context
import android.net.ConnectivityManager
import androidx.room.withTransaction
import app.bindery.data.ApiException
import app.bindery.data.BinderyApi
import app.bindery.data.BinderyDb
import app.bindery.data.BookDto
import app.bindery.data.BookFiles
import app.bindery.data.BookRow
import app.bindery.data.HighlightDto
import app.bindery.data.HighlightRow
import app.bindery.data.HighlightWriteDto
import app.bindery.data.LibraryCheck
import app.bindery.data.LocatorDto
import app.bindery.data.PositionDto
import app.bindery.data.PositionRow
import app.bindery.data.PositionWriteDto
import app.bindery.data.Prefs
import app.bindery.data.UnauthorizedException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.io.IOException
import java.time.Instant
import java.time.OffsetDateTime

data class SyncState(
    val running: Boolean = false,
    /** For a person, not a log: why the last sync did not finish. */
    val error: String? = null,
)

data class SyncOutcome(
    /** Books whose file was replaced by a newer one — "has new chapters". */
    val updated: List<String> = emptyList(),
    /** Books downloaded for the first time. */
    val added: List<String> = emptyList(),
    val failed: Boolean = false,
)

/**
 * Keeps the device's copy of the shelf current: the loop of docs/CLIENT-API.md §6.
 *
 * One sync runs at a time, whoever asked — the worker, the app coming to the foreground,
 * or a pull on the library. Nothing here is needed to read: a book already on the device
 * opens whether or not any of this ever succeeds.
 */
class SyncEngine(
    private val context: Context,
    private val prefs: Prefs,
    private val db: BinderyDb,
    private val files: BookFiles,
) {
    private val mutex = Mutex()

    private val _state = MutableStateFlow(SyncState())
    val state: StateFlow<SyncState> = _state.asStateFlow()

    /** Fraction done for each book downloading right now. */
    private val _downloads = MutableStateFlow<Map<String, Float>>(emptyMap())
    val downloads: StateFlow<Map<String, Float>> = _downloads.asStateFlow()

    /**
     * @param onlyBook download just this book, and do it on any network: the person asked.
     * @param beforeDownloads called once if files are about to be fetched, so a background
     *   worker can ask to keep running.
     */
    suspend fun sync(onlyBook: String? = null, beforeDownloads: suspend (Int) -> Unit = {}): SyncOutcome = mutex.withLock {
        val pairing = prefs.pairingNow() ?: return SyncOutcome()
        if (pairing.rejected) return SyncOutcome(failed = true)

        val api = BinderyApi(pairing.serverUrl, pairing.token)
        _state.value = SyncState(running = true)

        try {
            refreshShelf(api)
            syncPositions(api)
            syncHighlights(api)
            fetchCovers(api)
            val outcome = fetchFiles(api, onlyBook, beforeDownloads)

            prefs.setLastSync(System.currentTimeMillis())
            // Not cleared: highlights that could not be sent have left their reason here.
            _state.update { it.copy(running = false) }
            outcome
        } catch (e: CancellationException) {
            _state.value = SyncState()
            throw e
        } catch (e: UnauthorizedException) {
            prefs.setRejected(true)
            _state.value = SyncState(error = "This device is no longer signed in. Sign in again to keep syncing.")
            SyncOutcome(failed = true)
        } catch (e: IOException) {
            _state.value = SyncState(error = "Couldn't reach ${pairing.serverName}. Your downloaded books still open.")
            SyncOutcome(failed = true)
        } catch (e: RuntimeException) {
            // A response this version cannot read. Say so rather than loop on it.
            _state.value = SyncState(error = "The server sent something this version of the app does not understand.")
            SyncOutcome(failed = true)
        }
    }

    /** Pushes reading positions and highlights without touching the shelf; cheap enough for every pause. */
    suspend fun pushReading() {
        quietly(::push)
        // On their own: a position the server will not take must not hold back what someone wrote.
        quietly(::sendHighlights)
    }

    /** Highlights only, both ways: asked when a book opens, so it shows what was marked elsewhere. */
    suspend fun refreshHighlights() = quietly(::syncHighlights)

    private suspend fun quietly(work: suspend (BinderyApi) -> Unit) = mutex.withLock {
        val pairing = prefs.pairingNow()?.takeUnless { it.rejected } ?: return@withLock
        try {
            work(BinderyApi(pairing.serverUrl, pairing.token))
        } catch (e: UnauthorizedException) {
            prefs.setRejected(true)
        } catch (_: IOException) {
            // Stays dirty; the next sync carries it.
        } catch (e: CancellationException) {
            throw e
        } catch (_: RuntimeException) {
        }
    }

    /**
     * The newest position another device has for [bookId], if it is ahead of this one.
     * Asked when a book opens, so "continue on the tablet" works without waiting for a sync.
     */
    suspend fun newerElsewhere(bookId: String): PositionRow? {
        val pairing = prefs.pairingNow()?.takeUnless { it.rejected } ?: return null
        val remote = try {
            BinderyApi(pairing.serverUrl, pairing.token).position(bookId)
        } catch (_: IOException) {
            null
        } catch (_: RuntimeException) {
            null
        } ?: return null

        if (remote.mine) return null
        val local = db.positions().find(bookId)
        val row = remote.toRow() ?: return null
        return row.takeIf { local == null || row.readAt > local.readAt }
    }

    suspend fun removeDownload(bookId: String) = mutex.withLock {
        db.books().setWanted(bookId, false)
        db.books().setDownloaded(bookId, null, hasNew = false)
        files.epub(bookId).delete()
        files.partial(bookId).delete()
    }

    suspend fun want(bookId: String) = db.books().setWanted(bookId, true)

    /**
     * Forget the server: every book, cover and position that came from it.
     *
     * @param keepHighlights the same person is about to pair with the same server again.
     *   What they wrote while the old token was refused is nowhere but here.
     */
    suspend fun unpair(keepHighlights: Boolean = false) = mutex.withLock {
        prefs.unpair()
        db.withTransaction {
            db.books().clear()
            db.positions().clear()
            if (!keepHighlights) db.highlights().clear()
        }
        files.clear()
        _state.value = SyncState()
    }

    // ------------------------------------------------------------------ shelf

    private suspend fun refreshShelf(api: BinderyApi) {
        val check = api.library(prefs.libraryRevision())
        if (check !is LibraryCheck.Changed) return

        val listed = walk(api)
        val downloadAll = prefs.syncNow().downloadAll
        val removed = mutableListOf<String>()

        db.withTransaction {
            val existing = db.books().all().associateBy { it.id }
            db.books().upsert(listed.second.map { it.toRow(existing[it.id], downloadAll) })

            removed += existing.keys - listed.second.map { it.id }.toSet()
            if (removed.isNotEmpty()) {
                db.books().delete(removed)
                db.positions().delete(removed)
            }
        }

        removed.forEach(files::remove)
        prefs.setLibraryRevision(listed.first)
    }

    /**
     * Every page under one revision. A revision that changes mid-walk means a page may have
     * shifted under us — and a book missed that way would be deleted as "no longer listed" —
     * so the walk starts over rather than trusting what it has.
     */
    private suspend fun walk(api: BinderyApi): Pair<String, List<BookDto>> {
        repeat(4) {
            val first = api.books(0)
            val books = first.items.toMutableList()
            var consistent = true

            for (page in 1 until first.pageCount) {
                val next = api.books(page)
                if (next.revision != first.revision) {
                    consistent = false
                    break
                }
                books += next.items
            }

            if (consistent) return first.revision to books
        }

        throw IOException("The shelf kept changing while it was being read.")
    }

    // ------------------------------------------------------------------ positions

    private suspend fun syncPositions(api: BinderyApi) {
        push(api)

        val shelf = db.books().all().map { it.id }.toSet()

        for (remote in api.positions()) {
            if (remote.bookId !in shelf) continue
            val row = remote.toRow() ?: continue
            val local = db.positions().find(remote.bookId)

            // A position read here and not yet pushed is never overwritten; the push above
            // has already had its chance, and the server keeps whichever is newer.
            if (local == null || (!local.dirty && row.readAt > local.readAt)) {
                db.positions().upsert(row)
            }
        }
    }

    private suspend fun push(api: BinderyApi) {
        for (row in db.positions().dirty()) {
            if (row.approximate) continue
            api.putPosition(
                row.bookId,
                PositionWriteDto(
                    LocatorDto(row.href, row.spineIndex, row.progression, row.totalProgression),
                    Instant.ofEpochMilli(row.readAt).toString(),
                ),
            )
            db.positions().markPushed(row.bookId, row.readAt)
        }
    }

    // ------------------------------------------------------------------ highlights

    private suspend fun syncHighlights(api: BinderyApi) {
        try {
            sendHighlights(api)

            do {
                val page = api.highlights(prefs.highlightCursor())
                db.withTransaction {
                    for (remote in page.items) {
                        // Changed here while this was on its way: that change is sent next, and
                        // the server decides which of the two is newer.
                        if (db.highlights().find(remote.id)?.dirty == true) continue
                        if (remote.deleted) db.highlights().delete(remote.id) else db.highlights().upsert(remote.toRow())
                    }
                }
                // After the rows, so a crash between the two repeats the page rather than skips it.
                prefs.setHighlightCursor(page.cursor)
            } while (page.more)
        } catch (e: ApiException) {
            // A server older than highlights. They wait here until it is not.
            if (e.status != 404) throw e
        }
    }

    /**
     * Sends what is waiting. A server from before highlights has no such address; nor, it
     * seems from here, does one behind a proxy that lets only reading through. The second is
     * worth saying: everything else works, and the highlights would wait for ever unseen.
     */
    private suspend fun sendHighlights(api: BinderyApi) {
        try {
            pushHighlights(api)
        } catch (e: ApiException) {
            if (e.status != 404 && e.status != 405) throw e
            api.highlights(prefs.highlightCursor())
            val server = prefs.pairingNow()?.serverName ?: "The server"
            _state.update { it.copy(error = "$server can't be sent highlights at this address. They are kept on this device.") }
        }
    }

    private suspend fun pushHighlights(api: BinderyApi) {
        for (batch in db.highlights().dirty().chunked(100)) {
            val sent = batch.associateBy { it.id }
            for (result in api.sendHighlights(batch.map { it.toWrite() })) {
                val row = sent[result.id] ?: continue
                val theirs = result.highlight

                db.withTransaction {
                    when {
                        // Changed again in the meantime: that change is still to be sent.
                        db.highlights().find(row.id)?.modifiedAt != row.modifiedAt -> Unit
                        result.status == "superseded" && theirs != null ->
                            if (theirs.deleted) db.highlights().delete(row.id) else db.highlights().upsert(theirs.toRow())
                        row.deleted -> db.highlights().delete(row.id)
                        // Its book is not on the shelf, which may change; until then this is
                        // the only copy (CLIENT-API.md §5.4).
                        result.status == "not_found" -> Unit
                        // Stored, or refused as it is: either way there is nothing left to send.
                        else -> db.highlights().markSent(row.id, row.modifiedAt)
                    }
                }
            }
        }
    }

    // ------------------------------------------------------------------ files

    private suspend fun fetchCovers(api: BinderyApi) {
        for (book in db.books().all()) {
            val href = book.coverHref
            if (href == null) {
                if (book.coverRevision != null) {
                    files.cover(book.id).delete()
                    db.books().setCoverRevision(book.id, null)
                }
                continue
            }
            if (book.coverRevision == book.revision && files.cover(book.id).exists()) continue

            try {
                val partial = files.coverPartial(book.id)
                api.download(href, partial)
                moveInto(partial, files.cover(book.id))
                db.books().setCoverRevision(book.id, book.revision)
            } catch (e: UnauthorizedException) {
                throw e
            } catch (_: IOException) {
                // A cover is decoration. The next sync tries again.
            }
        }
    }

    private suspend fun fetchFiles(
        api: BinderyApi,
        onlyBook: String?,
        beforeDownloads: suspend (Int) -> Unit,
    ): SyncOutcome {
        val pending = db.books().all().filter { it.needsDownload && (onlyBook == null || it.id == onlyBook) }
        if (pending.isEmpty()) return SyncOutcome()

        // Someone tapping "download" has decided about their data plan already.
        if (onlyBook == null && prefs.syncNow().wifiOnly && isMetered()) return SyncOutcome()

        beforeDownloads(pending.size)

        val updated = mutableListOf<String>()
        val added = mutableListOf<String>()

        for (book in pending) {
            _downloads.update { it + (book.id to 0f) }
            try {
                val partial = files.partial(book.id)
                val sha = api.download(book.fileHref!!, partial) { bytes ->
                    if (book.remoteSize > 0) {
                        val fraction = (bytes.toFloat() / book.remoteSize).coerceIn(0f, 1f)
                        _downloads.update { it + (book.id to fraction) }
                    }
                }

                // The hash is the file's identity: a body that does not match is not the
                // book, and must not replace a copy that is.
                if (!book.remoteSha.isNullOrEmpty() && !sha.equals(book.remoteSha, ignoreCase = true)) {
                    partial.delete()
                    throw IOException("The download of ${book.title} did not match its checksum.")
                }

                moveInto(partial, files.epub(book.id))
                db.books().setDownloaded(book.id, book.remoteSha?.takeIf { it.isNotEmpty() } ?: sha, hasNew = book.isDownloaded)
                (if (book.isDownloaded) updated else added) += book.title
            } catch (e: UnauthorizedException) {
                throw e
            } catch (_: IOException) {
                db.books().setFailed(book.id)
            } finally {
                _downloads.update { it - book.id }
            }
        }

        return SyncOutcome(updated = updated, added = added)
    }

    /** Replace in one step: a reader with the old file open keeps reading the old file. */
    private suspend fun moveInto(partial: java.io.File, target: java.io.File) = withContext(Dispatchers.IO) {
        if (!partial.renameTo(target)) {
            partial.copyTo(target, overwrite = true)
            partial.delete()
        }
    }

    private fun isMetered(): Boolean =
        context.getSystemService(ConnectivityManager::class.java)?.isActiveNetworkMetered ?: false
}

internal fun parseInstant(value: String): Long =
    runCatching { OffsetDateTime.parse(value).toInstant().toEpochMilli() }
        .recoverCatching { Instant.parse(value).toEpochMilli() }
        .getOrDefault(0L)

internal fun BookDto.toRow(old: BookRow?, downloadAll: Boolean): BookRow {
    val epub = files.firstOrNull { it.format.equals("epub", ignoreCase = true) }
    val sha = epub?.sha256?.lowercase()

    return BookRow(
        id = id,
        revision = revision,
        title = title,
        sortTitle = sortTitle,
        authors = authors,
        seriesName = series?.name,
        seriesIndex = series?.index,
        summary = summary,
        tags = tags,
        chapters = chapters,
        addedAt = parseInstant(addedAt),
        updatedAt = parseInstant(updatedAt),
        sourceUrl = source?.url,
        coverHref = cover?.href,
        fileHref = epub?.href,
        remoteSha = sha,
        remoteSize = epub?.sizeBytes ?: 0,
        localSha = old?.localSha,
        wanted = old?.wanted ?: downloadAll,
        hasNewContent = old?.hasNewContent ?: false,
        lastOpenedAt = old?.lastOpenedAt,
        coverRevision = old?.coverRevision,
        // A new file is a new chance; an old failure says nothing about it.
        downloadFailed = old?.downloadFailed == true && old.remoteSha == sha,
    )
}

internal fun HighlightDto.toRow() = HighlightRow(
    id = id, bookId = bookId, text = text, note = note, color = color, before = before, after = after,
    href = locator.href, spineIndex = locator.spineIndex, progression = locator.progression, totalProgression = locator.totalProgression,
    chapter = chapter, createdAt = parseInstant(createdAt), modifiedAt = parseInstant(modifiedAt), deleted = deleted, dirty = false,
)

internal fun HighlightRow.toWrite(): HighlightWriteDto {
    val modified = Instant.ofEpochMilli(modifiedAt).toString()
    if (deleted) return HighlightWriteDto(id, modified, deleted = true)
    return HighlightWriteDto(
        id = id, modifiedAt = modified, bookId = bookId, text = text, note = note, color = color, before = before, after = after,
        locator = LocatorDto(href, spineIndex, progression, totalProgression), chapter = chapter,
        createdAt = Instant.ofEpochMilli(createdAt).toString(),
    )
}

internal fun PositionDto.toRow(): PositionRow? {
    val at = parseInstant(readAt)
    val locator = locator

    return when {
        locator != null -> PositionRow(
            bookId, locator.href, locator.spineIndex, locator.progression, locator.totalProgression,
            readAt = at, dirty = false, deviceName = device.name.takeUnless { mine },
        )
        // Another kind of reader: all it can tell us is how far through the book it was.
        percentage != null -> PositionRow(
            bookId, null, 0, 0.0, percentage.coerceIn(0.0, 1.0),
            readAt = at, dirty = false, deviceName = device.name.takeUnless { mine }, approximate = true,
        )
        else -> null
    }
}
