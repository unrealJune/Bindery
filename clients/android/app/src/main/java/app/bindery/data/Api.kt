package app.bindery.data

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import java.io.File
import java.io.IOException
import java.security.MessageDigest
import java.util.concurrent.TimeUnit

// The wire types of docs/CLIENT-API.md, version 1. Keep them a transcription of that
// document: anything the app wants to remember beyond it belongs in the database rows.

@Serializable
data class SessionDto(
    val api: ApiDto,
    val server: ServerDto,
    val account: AccountDto = AccountDto(),
    val device: DeviceDto,
    val capabilities: List<String> = emptyList(),
    val telemetry: TelemetryDto? = null,
)

/** Where the operator invites diagnostics to be sent (§3.1). */
@Serializable data class TelemetryDto(val otlp: String? = null)
@Serializable data class ApiDto(val version: String)
@Serializable data class ServerDto(val name: String, val version: String)
@Serializable data class AccountDto(val displayName: String? = null)
@Serializable data class DeviceDto(val id: String, val name: String? = null, val canAddBooks: Boolean = false)

@Serializable data class ErrorDto(val error: String = "", val message: String = "")
@Serializable data class IngestDto(val url: String)
@Serializable data class CodeDto(val code: String, val verifier: String)
@Serializable data class TokenDto(val token: String)

@Serializable data class LibraryDto(val revision: String, val bookCount: Int)

@Serializable
data class BookPageDto(
    val revision: String,
    val total: Int,
    val page: Int,
    val pageCount: Int,
    val items: List<BookDto>,
)

@Serializable
data class BookDto(
    val id: String,
    val revision: String,
    val title: String,
    val sortTitle: String,
    val authors: List<String> = emptyList(),
    val series: SeriesDto? = null,
    val summary: String? = null,
    val language: String? = null,
    val tags: List<String> = emptyList(),
    val chapters: Int? = null,
    val published: String? = null,
    val addedAt: String,
    val updatedAt: String,
    val source: SourceDto? = null,
    val cover: LinkDto? = null,
    val files: List<FileDto> = emptyList(),
)

@Serializable data class SeriesDto(val name: String, val index: Double? = null)
@Serializable data class SourceDto(val url: String, val plugin: String? = null)
@Serializable data class LinkDto(val href: String)

@Serializable
data class FileDto(
    val format: String,
    val contentType: String = "",
    val sizeBytes: Long = 0,
    val sha256: String = "",
    val href: String,
)

@Serializable
data class LocatorDto(
    val href: String? = null,
    val spineIndex: Int,
    val progression: Double,
    val totalProgression: Double,
)

@Serializable
data class PositionDto(
    val bookId: String,
    val locator: LocatorDto? = null,
    val percentage: Double? = null,
    val readAt: String,
    val device: DeviceDto,
    val mine: Boolean = false,
)

@Serializable data class PositionListDto(val items: List<PositionDto> = emptyList())
@Serializable data class PositionWriteDto(val locator: LocatorDto, val readAt: String)

@Serializable
data class HighlightDto(
    val id: String,
    val bookId: String,
    val text: String = "",
    val note: String? = null,
    val color: String = "yellow",
    val before: String? = null,
    val after: String? = null,
    val locator: LocatorDto,
    val chapter: String? = null,
    val createdAt: String,
    val modifiedAt: String,
    val deleted: Boolean = false,
)

@Serializable data class HighlightPageDto(val items: List<HighlightDto> = emptyList(), val cursor: String, val more: Boolean = false)

/** One change to send: a whole highlight, or a deletion with nothing but its id and time. */
@Serializable
data class HighlightWriteDto(
    val id: String,
    val modifiedAt: String,
    val bookId: String? = null,
    val text: String? = null,
    val note: String? = null,
    val color: String? = null,
    val before: String? = null,
    val after: String? = null,
    val locator: LocatorDto? = null,
    val chapter: String? = null,
    val createdAt: String? = null,
    val deleted: Boolean = false,
)

@Serializable data class HighlightBatchDto(val items: List<HighlightWriteDto>)
@Serializable data class HighlightResultDto(val id: String, val status: String, val highlight: HighlightDto? = null, val message: String? = null)
@Serializable data class HighlightResultsDto(val results: List<HighlightResultDto> = emptyList())

/** The token was refused: stop syncing, keep reading, ask to be paired again. */
class UnauthorizedException : IOException("The server no longer accepts this device's token.")

/** The token is good, but not for this: adding books needs signing in (§7). Nothing else changes. */
class NotAllowedException : IOException("This device can't add books yet.")

/** The server understood and said no; the message is its own, for the person. */
class RefusedException(message: String) : IOException(message)

class ApiException(val status: Int, message: String) : IOException(message)

sealed interface LibraryCheck {
    data object Unchanged : LibraryCheck
    data class Changed(val library: LibraryDto) : LibraryCheck
}

/**
 * One paired server. Stateless: every call takes nothing but what the contract needs, so
 * the same class serves pairing (before anything is stored) and syncing.
 */
class BinderyApi(serverUrl: String, private val token: String, private val http: OkHttpClient = defaultClient) {

    private val base: HttpUrl = normalize(serverUrl) ?: throw IllegalArgumentException("Not a web address: $serverUrl")

    suspend fun session(): SessionDto = get("/client/v1/")

    suspend fun library(knownRevision: String?): LibraryCheck = io {
        val request = request("/client/v1/library").apply {
            if (!knownRevision.isNullOrEmpty()) header("If-None-Match", "\"$knownRevision\"")
        }.build()

        http.newCall(request).execute().use { response ->
            if (response.code == 304) return@io LibraryCheck.Unchanged
            LibraryCheck.Changed(json.decodeFromString(response.checked().body.string()))
        }
    }

    suspend fun books(page: Int, size: Int = 200): BookPageDto = get("/client/v1/books?page=$page&size=$size")

    suspend fun positions(): List<PositionDto> = get<PositionListDto>("/client/v1/progress").items

    /** The newest position for one book among the person's devices; null when there is none. */
    suspend fun position(bookId: String): PositionDto? = io {
        http.newCall(request("/client/v1/books/$bookId/progress").build()).execute().use { response ->
            if (response.code == 404) null else json.decodeFromString<PositionDto>(response.checked().body.string())
        }
    }

    suspend fun putPosition(bookId: String, write: PositionWriteDto): PositionDto? = io {
        val body = json.encodeToString(PositionWriteDto.serializer(), write).toRequestBody(JSON)
        http.newCall(request("/client/v1/books/$bookId/progress").put(body).build()).execute().use { response ->
            // A book that has left the shelf has no position to keep; that is not a failure.
            if (response.code == 404) null else json.decodeFromString<PositionDto>(response.checked().body.string())
        }
    }

    /** What has changed since [cursor], or every highlight when there is none. */
    suspend fun highlights(cursor: String?): HighlightPageDto =
        get("/client/v1/highlights" + if (cursor == null) "" else "?since=$cursor")

    suspend fun sendHighlights(items: List<HighlightWriteDto>): List<HighlightResultDto> = io {
        val body = json.encodeToString(HighlightBatchDto.serializer(), HighlightBatchDto(items)).toRequestBody(JSON)
        http.newCall(request("/client/v1/highlights").post(body).build()).execute().use { response ->
            json.decodeFromString<HighlightResultsDto>(response.checked().body.string()).results
        }
    }

    /** Asks the server to fetch [url] onto the shelf. Returning means accepted, not finished. */
    suspend fun ingest(url: String): Unit = io {
        val body = json.encodeToString(IngestDto.serializer(), IngestDto(url)).toRequestBody(JSON)
        http.newCall(request("/client/v1/ingest").post(body).build()).execute().use { response ->
            // Not `checked`: a 403 here is about adding books, not about the pairing.
            when (response.code) {
                400 -> throw RefusedException(response.errorMessage() ?: "The server couldn't use that link.")
                403 -> throw NotAllowedException()
                else -> response.checked()
            }
        }
    }

    /**
     * Streams [href] into [target], returning the lowercase hex SHA-256 of what was written.
     * The caller verifies it and moves the file into place; this never touches the real copy.
     */
    suspend fun download(href: String, target: File, onProgress: (Long) -> Unit = {}): String = io {
        http.newCall(request(href).build()).execute().use { response ->
            val digest = MessageDigest.getInstance("SHA-256")
            val buffer = ByteArray(64 * 1024)
            var total = 0L

            response.checked().body.byteStream().use { input ->
                target.outputStream().use { output ->
                    while (true) {
                        val read = input.read(buffer)
                        if (read < 0) break
                        output.write(buffer, 0, read)
                        digest.update(buffer, 0, read)
                        total += read
                        onProgress(total)
                    }
                }
            }

            digest.digest().joinToString("") { "%02x".format(it) }
        }
    }

    private suspend inline fun <reified T> get(path: String): T = io {
        http.newCall(request(path).build()).execute().use { json.decodeFromString<T>(it.checked().body.string()) }
    }

    /** Links in the contract are server-relative; resolve them against the paired address. */
    private fun request(path: String): Request.Builder {
        val url = base.resolve(base.encodedPath.trimEnd('/') + "/" + path.trimStart('/'))
            ?: throw IOException("Bad link from server: $path")
        return Request.Builder().url(url).header("Authorization", "Bearer $token").header("Accept", "application/json, */*")
    }

    private fun Response.errorMessage(): String? =
        runCatching { json.decodeFromString<ErrorDto>(body.string()).message }.getOrNull()?.takeIf { it.isNotBlank() }

    private fun Response.checked(): Response = when {
        isSuccessful -> this
        code == 401 || code == 403 -> throw UnauthorizedException()
        else -> throw ApiException(code, "The server answered $code.")
    }

    private suspend fun <T> io(block: () -> T): T = withContext(Dispatchers.IO) { block() }

    companion object {
        const val SUPPORTED_MAJOR = 1

        private val JSON = "application/json".toMediaType()

        val json = Json {
            ignoreUnknownKeys = true
            explicitNulls = false
        }

        val defaultClient: OkHttpClient by lazy {
            OkHttpClient.Builder()
                .connectTimeout(15, TimeUnit.SECONDS)
                .readTimeout(60, TimeUnit.SECONDS)
                .build()
        }

        /** Trades the code the browser brought back for this device's token (§2.2). */
        suspend fun redeem(signIn: SignIn, code: String, http: OkHttpClient = defaultClient): String = withContext(Dispatchers.IO) {
            val body = json.encodeToString(CodeDto.serializer(), CodeDto(code, signIn.verifier)).toRequestBody(JSON)
            http.newCall(Request.Builder().url("${signIn.server}/connect/token").post(body).build()).execute().use { response ->
                when {
                    response.isSuccessful -> json.decodeFromString<TokenDto>(response.body.string()).token
                    response.code == 400 -> throw RefusedException("That sign-in expired. Try again.")
                    else -> throw ApiException(response.code, "The server answered ${response.code}.")
                }
            }
        }

        /** What a person types becomes a base URL: a scheme if they left it off, no trailing slash. */
        fun normalize(input: String): HttpUrl? {
            val trimmed = input.trim().trimEnd('/')
            if (trimmed.isEmpty()) return null
            val withScheme = if ("://" in trimmed) trimmed else "https://$trimmed"
            return withScheme.toHttpUrlOrNull()?.takeIf { it.host.isNotEmpty() }
        }

        fun majorOf(version: String): Int? = version.substringBefore('.').toIntOrNull()
    }
}
