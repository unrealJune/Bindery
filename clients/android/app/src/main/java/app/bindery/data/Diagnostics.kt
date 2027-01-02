package app.bindery.data

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.os.Build
import app.bindery.BuildConfig
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.addJsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.io.File
import java.io.IOException
import java.time.Instant
import java.util.UUID
import java.util.concurrent.TimeUnit
import kotlin.math.roundToInt

/** Something that says how the app is running. Never what is read, or by whom. */
@Serializable
data class DiagnosticEvent(
    val name: String,
    val at: Long,
    val fields: Map<String, JsonPrimitive>,
    val id: String = UUID.randomUUID().toString(),
)

/** A number, a flag or a few words; null, and the field is left out. */
internal fun said(vararg fields: Pair<String, Any?>): Map<String, JsonPrimitive> = buildMap {
    for ((key, value) in fields) when (value) {
        null -> Unit
        is Boolean -> put(key, JsonPrimitive(value))
        is Number -> put(key, JsonPrimitive(value))
        else -> put(key, JsonPrimitive(value.toString()))
    }
}

internal fun Double.toThousandths() = (this * 1000).roundToInt() / 1000.0

/**
 * What the app has noticed about itself, kept until it can be sent to the collector the
 * server's operator named (docs/CLIENT-API.md §3.1).
 *
 * That collector is not Bindery: it is sent no credential, and what goes to it carries a
 * random install id, never the token, the account, or anything about a book. The Apple app
 * sends the same events in the same shape.
 */
class DiagnosticsLog(
    directory: File,
    private val http: OkHttpClient = quick,
    /** Off, nothing is noted or sent; whoever switches it off also calls [clear]. */
    private val enabled: suspend () -> Boolean,
) {
    @Serializable
    private data class Saved(
        val install: String = UUID.randomUUID().toString(),
        val events: List<DiagnosticEvent> = emptyList(),
        /** The newest of the system's exit records already noted. */
        val exitsSeen: Long = 0,
    )

    private val file = directory.resolve("diagnostics.json")
    /** Written as the app is dying, when nothing but a plain write can be counted on. */
    private val crash = directory.resolve("crash.json")
    private val changing = Mutex()
    private val sending = Mutex()
    private var held: Saved? = null

    private suspend fun <T> change(work: (Saved) -> Pair<Saved, T>): T = changing.withLock {
        withContext(Dispatchers.IO) {
            val before = held ?: runCatching { BinderyApi.json.decodeFromString<Saved>(file.readText()) }.getOrDefault(Saved())
            val (after, answer) = work(before)
            held = after
            if (after != before) runCatching {
                val partial = File(file.path + ".part")
                partial.writeText(BinderyApi.json.encodeToString(Saved.serializer(), after))
                partial.renameTo(file)
            }
            answer
        }
    }

    suspend fun waiting(): List<DiagnosticEvent> = change { it to it.events }

    suspend fun record(events: List<DiagnosticEvent>) {
        if (events.isEmpty() || !enabled()) return
        change { it.copy(events = (it.events + events).takeLast(MOST)) to Unit }
    }

    /** Forgets what was noted, the install id with it. */
    suspend fun clear() = changing.withLock {
        withContext(Dispatchers.IO) {
            held = Saved()
            file.delete()
            crash.delete()
            Unit
        }
    }

    /**
     * Sends what is waiting. The server is asked where each time there is something to send,
     * so an operator who stops inviting it stops getting it.
     */
    suspend fun send(api: BinderyApi) {
        if (!sending.tryLock()) return
        try {
            if (!enabled() || waiting().isEmpty()) return
            val collector = api.session().telemetry?.otlp?.let(BinderyApi::normalize) ?: return
            val url = collector.newBuilder().addPathSegments("v1/logs").build()

            while (enabled()) {
                val (install, going) = change { it to (it.install to it.events.take(BATCH)) }
                if (going.isEmpty()) return
                val body = otlp(going, device() + ("device.id" to install), System.currentTimeMillis()).toRequestBody(JSON)
                val status = withContext(Dispatchers.IO) { http.newCall(Request.Builder().url(url).post(body).build()).execute().use { it.code } }

                // Refused as it is, it would be refused for ever, and hold back what comes after.
                val refused = status in 400..499 && status !in listOf(401, 403, 404, 408, 429)
                if (status !in 200..299 && !refused) return
                val gone = going.mapTo(HashSet()) { it.id }
                change { it.copy(events = it.events.filter { event -> event.id !in gone }) to Unit }
            }
        } catch (_: IOException) {
            // Still waiting; the next sync carries it.
        } catch (_: IllegalArgumentException) {
            // An answer this version cannot read.
        } finally {
            sending.unlock()
        }
    }

    // ------------------------------------------------------------------ what went wrong

    /** Notes a crash before the app goes, then lets it go as it would have. */
    fun watchForCrashes() {
        val then = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, error ->
            runCatching { crash.writeText(BinderyApi.json.encodeToString(DiagnosticEvent.serializer(), crashed(error, System.currentTimeMillis()))) }
            then?.uncaughtException(thread, error)
        }
    }

    /** What ended the app since it last asked: its own crash, and what Android says of the rest. */
    suspend fun noteExits(context: Context) {
        val crashed = withContext(Dispatchers.IO) {
            runCatching { BinderyApi.json.decodeFromString<DiagnosticEvent>(crash.readText()) }.getOrNull().also { crash.delete() }
        }
        record(listOfNotNull(crashed))

        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R || !enabled()) return
        val exits = runCatching {
            context.getSystemService(ActivityManager::class.java).getHistoricalProcessExitReasons(null, 0, 0)
        }.getOrDefault(emptyList())
        val newest = exits.maxOfOrNull { it.timestamp } ?: return
        val seen = change { it.copy(exitsSeen = maxOf(it.exitsSeen, newest)) to it.exitsSeen }
        // The first time, they are from before anyone was asked.
        if (seen == 0L) return
        record(
            withContext(Dispatchers.IO) { exits.filter { it.timestamp > seen }.sortedBy { it.timestamp }.mapNotNull(::ended) },
        )
    }

    companion object {
        /** Months of reading. Past it the oldest go: nobody has asked for them. */
        internal const val MOST = 500
        private const val BATCH = 200
        private const val FRAMES = 60
        private val JSON = "application/json".toMediaType()

        /** Nobody is waiting for these, and nothing should wait on them. */
        private val quick by lazy { BinderyApi.defaultClient.newBuilder().callTimeout(20, TimeUnit.SECONDS).build() }

        /** What kind of device this is, and nothing of whose. */
        private fun device() = mapOf(
            "service.name" to "bindery-android",
            "service.version" to "${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})",
            "device.manufacturer" to Build.MANUFACTURER.orEmpty(),
            "device.model.identifier" to Build.MODEL.orEmpty(),
            "os.name" to "Android",
            "os.version" to Build.VERSION.RELEASE.orEmpty(),
        )

        /** An exception's own message is left out: it can quote what it choked on. */
        internal fun crashed(error: Throwable, at: Long): DiagnosticEvent {
            val causes = generateSequence(error) { it.cause }.take(8).toList()
            return DiagnosticEvent(
                "crash", at,
                said(
                    "exception" to causes.joinToString(" < ") { it.javaClass.name },
                    "stack" to causes.last().stackTrace.take(FRAMES).joinToString("\n"),
                    "app_version" to "${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})",
                ),
            )
        }

        @androidx.annotation.RequiresApi(Build.VERSION_CODES.R)
        private fun ended(exit: ApplicationExitInfo): DiagnosticEvent? {
            val reason = when (exit.reason) {
                ApplicationExitInfo.REASON_ANR -> "not_responding"
                ApplicationExitInfo.REASON_CRASH_NATIVE -> "native_crash"
                ApplicationExitInfo.REASON_LOW_MEMORY -> "low_memory"
                ApplicationExitInfo.REASON_EXCESSIVE_RESOURCE_USAGE -> "excessive_resource_usage"
                ApplicationExitInfo.REASON_INITIALIZATION_FAILURE -> "initialization_failure"
                ApplicationExitInfo.REASON_SIGNALED -> "signaled"
                // Its own crashes are noted with their stack; the rest is ordinary life.
                else -> return null
            }
            val trace = if (exit.reason != ApplicationExitInfo.REASON_ANR) null
            else runCatching { exit.traceInputStream?.bufferedReader()?.useLines(::mainThread) }.getOrNull()
            return DiagnosticEvent(
                "exit", exit.timestamp,
                said(
                    "reason" to reason,
                    "foreground" to (exit.importance <= ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND),
                    "memory_mb" to (exit.rss / 1024).takeIf { it > 0 },
                    "signal" to exit.status.takeIf { exit.reason == ApplicationExitInfo.REASON_SIGNALED },
                    "stack" to trace,
                ),
            )
        }

        /** The main thread's frames from the system's dump of every thread. */
        internal fun mainThread(lines: Sequence<String>): String? = lines
            .dropWhile { !it.startsWith("\"main\"") }.drop(1).takeWhile { it.isNotBlank() }
            .map { it.trim() }.filter { it.startsWith("at ") || it.startsWith("native:") }
            .take(FRAMES).joinToString("\n").ifEmpty { null }

        /**
         * The body of an OTLP/HTTP logs request. An event's name is the record's body and its
         * fields are attributes, as the KOReader plugin sends them.
         *
         * Records are stamped with when they are sent, and say when they happened in
         * `occurred_at`. Loki drops what is over an hour older than the newest line of its
         * stream, and every Android device shares one: a phone that sends yesterday's reading
         * after a tablet sent today's would lose it, and be told it had arrived.
         */
        internal fun otlp(events: List<DiagnosticEvent>, resource: Map<String, String>, sentAt: Long): String = buildJsonObject {
            putJsonArray("resourceLogs") {
                addJsonObject {
                    putJsonObject("resource") { put("attributes", attributes(resource.mapValues { JsonPrimitive(it.value) })) }
                    putJsonArray("scopeLogs") {
                        addJsonObject {
                            putJsonObject("scope") { put("name", "bindery.android") }
                            putJsonArray("logRecords") {
                                for (event in events) addJsonObject {
                                    put("timeUnixNano", "${sentAt}000000")
                                    put("severityNumber", 9)
                                    put("severityText", "INFO")
                                    putJsonObject("body") { put("stringValue", event.name) }
                                    put("attributes", attributes(event.fields + ("occurred_at" to JsonPrimitive(Instant.ofEpochMilli(event.at).toString()))))
                                }
                            }
                        }
                    }
                }
            }
        }.toString()

        private fun attributes(fields: Map<String, JsonPrimitive>): JsonArray = buildJsonArray {
            for ((key, value) in fields.toSortedMap()) addJsonObject {
                put("key", key)
                putJsonObject("value") {
                    when {
                        value.isString -> put("stringValue", value)
                        value.booleanOrNull != null -> put("boolValue", value)
                        // OTLP's JSON carries 64-bit integers as strings.
                        value.longOrNull != null -> put("intValue", value.content)
                        else -> put("doubleValue", value)
                    }
                }
            }
        }
    }
}
