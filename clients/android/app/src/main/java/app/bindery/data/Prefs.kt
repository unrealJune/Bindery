package app.bindery.data

import android.content.Context
import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.booleanPreferencesKey
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.floatPreferencesKey
import androidx.datastore.preferences.core.intPreferencesKey
import androidx.datastore.preferences.core.longPreferencesKey
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map

private val Context.store: DataStore<Preferences> by preferencesDataStore("bindery")

/** The server this device is paired with. */
data class Pairing(
    val serverUrl: String,
    val token: String,
    val serverName: String,
    val accountName: String?,
    val deviceName: String?,
    /** The server refused the token; reading still works, syncing waits for a new pairing. */
    val rejected: Boolean,
    /** This device signed in, so it may add books as well as read them (docs/CLIENT-API.md §7). */
    val canAddBooks: Boolean = false,
)

data class SyncSettings(
    /** Keep every book on the device, rather than only the ones chosen. */
    val downloadAll: Boolean = true,
    val wifiOnly: Boolean = false,
    /** Hours between background checks; 0 turns them off. */
    val intervalHours: Int = 6,
    val notifyUpdates: Boolean = true,
    /** Battery use and crashes go to the collector the server names, if it names one. */
    val shareDiagnostics: Boolean = true,
)

enum class ReaderTheme { SYSTEM, LIGHT, SEPIA, DARK, BLACK }
enum class ReaderFont { PUBLISHER, SERIF, SANS }

data class ReaderSettings(
    val theme: ReaderTheme = ReaderTheme.SYSTEM,
    val font: ReaderFont = ReaderFont.PUBLISHER,
    /** Percent of the book's own size. */
    val textScale: Int = 100,
    /** Line height as a multiple; 0 leaves the book's own. */
    val lineHeight: Float = 0f,
    /** Side margin in dp. */
    val margin: Int = 24,
    val justify: Boolean = false,
    /** Break long words at line ends. Separate from justify: ragged text hyphenates too. */
    val hyphenate: Boolean = true,
    /** Every stroke heavier, for low-contrast screens and tired eyes. */
    val bold: Boolean = false,
    /** Extra space in em; null leaves the book's own. */
    val letterSpacing: Float? = null,
    val wordSpacing: Float? = null,
    /** Space after each paragraph in em; null leaves the book's own. */
    val paragraphSpacing: Float? = null,
    /** First-line indent in em; null leaves the book's own. */
    val paragraphIndent: Float? = null,
    val paginated: Boolean = true,
    val keepScreenOn: Boolean = true,
    val volumeKeys: Boolean = true,
    /** The colour the next highlight is made in: the last one chosen. */
    val highlightColor: String = "yellow",
) {
    /** Nothing set that changes how the book lays out its own text. */
    val usesBookLayout: Boolean
        get() = font == ReaderFont.PUBLISHER && lineHeight == 0f && letterSpacing == null && wordSpacing == null &&
            paragraphSpacing == null && paragraphIndent == null && !bold

    fun bookLayout() = copy(
        font = ReaderFont.PUBLISHER, lineHeight = 0f, letterSpacing = null, wordSpacing = null,
        paragraphSpacing = null, paragraphIndent = null, bold = false,
    )
}

class Prefs(private val context: Context) {

    val pairing: Flow<Pairing?> = context.store.data.map { p ->
        val url = p[SERVER]
        val token = p[TOKEN]
        if (url.isNullOrEmpty() || token.isNullOrEmpty()) null
        else Pairing(url, token, p[SERVER_NAME] ?: "Bindery", p[ACCOUNT], p[DEVICE], p[REJECTED] ?: false, p[CAN_ADD] ?: false)
    }.distinctUntilChanged()

    val sync: Flow<SyncSettings> = context.store.data.map { p ->
        SyncSettings(
            downloadAll = p[DOWNLOAD_ALL] ?: true,
            wifiOnly = p[WIFI_ONLY] ?: false,
            intervalHours = p[INTERVAL] ?: 6,
            notifyUpdates = p[NOTIFY] ?: true,
            shareDiagnostics = p[DIAGNOSTICS] ?: true,
        )
    }.distinctUntilChanged()

    val reader: Flow<ReaderSettings> = context.store.data.map { p ->
        val defaults = ReaderSettings()
        ReaderSettings(
            theme = enumOr(p[R_THEME], defaults.theme),
            font = enumOr(p[R_FONT], defaults.font),
            textScale = p[R_SCALE] ?: defaults.textScale,
            lineHeight = p[R_LINE] ?: defaults.lineHeight,
            margin = p[R_MARGIN] ?: defaults.margin,
            justify = p[R_JUSTIFY] ?: defaults.justify,
            hyphenate = p[R_HYPHENATE] ?: defaults.hyphenate,
            bold = p[R_BOLD] ?: defaults.bold,
            letterSpacing = p[R_LETTER],
            wordSpacing = p[R_WORD],
            paragraphSpacing = p[R_PARA],
            paragraphIndent = p[R_INDENT],
            paginated = p[R_PAGINATED] ?: defaults.paginated,
            keepScreenOn = p[R_AWAKE] ?: defaults.keepScreenOn,
            volumeKeys = p[R_VOLUME] ?: defaults.volumeKeys,
            highlightColor = p[R_HIGHLIGHT] ?: defaults.highlightColor,
        )
    }.distinctUntilChanged()

    val lastSyncAt: Flow<Long?> = context.store.data.map { it[LAST_SYNC] }.distinctUntilChanged()
    val askedForNotifications: Flow<Boolean> = context.store.data.map { it[ASKED_NOTIFY] ?: false }

    suspend fun pairingNow(): Pairing? = pairing.first()
    suspend fun syncNow(): SyncSettings = sync.first()
    suspend fun libraryRevision(): String? = context.store.data.first()[REVISION]

    suspend fun highlightCursor(): String? = context.store.data.first()[HIGHLIGHTS]
    suspend fun setHighlightCursor(cursor: String) = context.store.edit { it[HIGHLIGHTS] = cursor }

    /** The sign-in the browser is off doing. Stored: the app may not survive the trip. */
    suspend fun signInNow(): SignIn? = context.store.data.first().let { p ->
        SignIn(p[SIGNIN_SERVER] ?: return null, p[SIGNIN_VERIFIER] ?: return null, p[SIGNIN_STATE] ?: return null)
    }

    suspend fun setSignIn(signIn: SignIn?) = context.store.edit {
        if (signIn == null) {
            listOf(SIGNIN_SERVER, SIGNIN_VERIFIER, SIGNIN_STATE).forEach { key -> it.remove(key) }
        } else {
            it[SIGNIN_SERVER] = signIn.server
            it[SIGNIN_VERIFIER] = signIn.verifier
            it[SIGNIN_STATE] = signIn.state
        }
    }

    suspend fun pair(url: String, token: String, session: SessionDto) = context.store.edit {
        it[SERVER] = url
        it[TOKEN] = token
        it[SERVER_NAME] = session.server.name
        session.account.displayName?.let { name -> it[ACCOUNT] = name } ?: it.remove(ACCOUNT)
        session.device.name?.let { name -> it[DEVICE] = name } ?: it.remove(DEVICE)
        it[REJECTED] = false
        it[CAN_ADD] = session.device.canAddBooks
        it.remove(REVISION)
        it.remove(HIGHLIGHTS)
        it.remove(LAST_SYNC)
    }

    suspend fun unpair() = context.store.edit {
        listOf(SERVER, TOKEN, SERVER_NAME, ACCOUNT, DEVICE, REVISION, HIGHLIGHTS).forEach { key -> it.remove(key) }
        it.remove(REJECTED)
        it.remove(CAN_ADD)
        it.remove(LAST_SYNC)
    }

    suspend fun setRejected(rejected: Boolean) = context.store.edit { it[REJECTED] = rejected }
    suspend fun setLibraryRevision(revision: String?) = context.store.edit {
        if (revision == null) it.remove(REVISION) else it[REVISION] = revision
    }
    suspend fun setLastSync(at: Long) = context.store.edit { it[LAST_SYNC] = at }
    suspend fun setAskedForNotifications() = context.store.edit { it[ASKED_NOTIFY] = true }

    suspend fun update(settings: SyncSettings) = context.store.edit {
        it[DOWNLOAD_ALL] = settings.downloadAll
        it[WIFI_ONLY] = settings.wifiOnly
        it[INTERVAL] = settings.intervalHours
        it[NOTIFY] = settings.notifyUpdates
        it[DIAGNOSTICS] = settings.shareDiagnostics
    }

    suspend fun update(settings: ReaderSettings) = context.store.edit {
        it[R_THEME] = settings.theme.name
        it[R_FONT] = settings.font.name
        it[R_SCALE] = settings.textScale
        it[R_LINE] = settings.lineHeight
        it[R_MARGIN] = settings.margin
        it[R_JUSTIFY] = settings.justify
        it[R_HYPHENATE] = settings.hyphenate
        it[R_BOLD] = settings.bold
        listOf(R_LETTER to settings.letterSpacing, R_WORD to settings.wordSpacing, R_PARA to settings.paragraphSpacing, R_INDENT to settings.paragraphIndent)
            .forEach { (key, value) -> if (value == null) it.remove(key) else it[key] = value }
        it[R_PAGINATED] = settings.paginated
        it[R_AWAKE] = settings.keepScreenOn
        it[R_VOLUME] = settings.volumeKeys
        it[R_HIGHLIGHT] = settings.highlightColor
    }

    private inline fun <reified T : Enum<T>> enumOr(name: String?, fallback: T): T =
        enumValues<T>().firstOrNull { it.name == name } ?: fallback

    private companion object {
        val SERVER = stringPreferencesKey("server")
        val TOKEN = stringPreferencesKey("token")
        val SERVER_NAME = stringPreferencesKey("server_name")
        val ACCOUNT = stringPreferencesKey("account")
        val DEVICE = stringPreferencesKey("device")
        val REJECTED = booleanPreferencesKey("rejected")
        val CAN_ADD = booleanPreferencesKey("can_add_books")
        val SIGNIN_SERVER = stringPreferencesKey("signin_server")
        val SIGNIN_VERIFIER = stringPreferencesKey("signin_verifier")
        val SIGNIN_STATE = stringPreferencesKey("signin_state")
        val REVISION = stringPreferencesKey("library_revision")
        val HIGHLIGHTS = stringPreferencesKey("highlight_cursor")
        val LAST_SYNC = longPreferencesKey("last_sync")
        val ASKED_NOTIFY = booleanPreferencesKey("asked_notify")
        val DOWNLOAD_ALL = booleanPreferencesKey("download_all")
        val WIFI_ONLY = booleanPreferencesKey("wifi_only")
        val INTERVAL = intPreferencesKey("interval_hours")
        val NOTIFY = booleanPreferencesKey("notify_updates")
        val DIAGNOSTICS = booleanPreferencesKey("share_diagnostics")
        val R_THEME = stringPreferencesKey("reader_theme")
        val R_FONT = stringPreferencesKey("reader_font")
        val R_SCALE = intPreferencesKey("reader_scale")
        val R_LINE = floatPreferencesKey("reader_line")
        val R_MARGIN = intPreferencesKey("reader_margin")
        val R_JUSTIFY = booleanPreferencesKey("reader_justify")
        val R_HYPHENATE = booleanPreferencesKey("reader_hyphenate")
        val R_BOLD = booleanPreferencesKey("reader_bold")
        val R_LETTER = floatPreferencesKey("reader_letter")
        val R_WORD = floatPreferencesKey("reader_word")
        val R_PARA = floatPreferencesKey("reader_paragraph")
        val R_INDENT = floatPreferencesKey("reader_indent")
        val R_PAGINATED = booleanPreferencesKey("reader_paginated")
        val R_AWAKE = booleanPreferencesKey("reader_awake")
        val R_VOLUME = booleanPreferencesKey("reader_volume")
        val R_HIGHLIGHT = stringPreferencesKey("reader_highlight")
    }
}

/** Where books and covers live on the device. */
class BookFiles(context: Context) {
    private val books = context.filesDir.resolve("books").apply { mkdirs() }
    private val covers = context.filesDir.resolve("covers").apply { mkdirs() }

    fun epub(id: String) = books.resolve("$id.epub")
    fun partial(id: String) = books.resolve("$id.epub.part")
    fun cover(id: String) = covers.resolve(id)
    fun coverPartial(id: String) = covers.resolve("$id.part")

    fun remove(id: String) {
        epub(id).delete()
        partial(id).delete()
        cover(id).delete()
    }

    fun clear() {
        books.listFiles()?.forEach { it.delete() }
        covers.listFiles()?.forEach { it.delete() }
    }
}
