package app.bindery

import android.app.ActivityManager
import android.app.Application
import android.app.ApplicationExitInfo
import androidx.test.core.app.ApplicationProvider
import app.bindery.data.BinderyApi
import app.bindery.data.DiagnosticEvent
import app.bindery.data.DiagnosticsLog
import app.bindery.data.said
import app.bindery.ui.reader.Power
import app.bindery.ui.reader.ReadingStretch
import kotlinx.coroutines.runBlocking
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import mockwebserver3.RecordedRequest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowActivityManager

/** What the app notes about itself, and what of it leaves the device. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class)
class DiagnosticsTest {
    @get:Rule val folder = TemporaryFolder()
    private val context = ApplicationProvider.getApplicationContext<Application>()
    private val server = MockWebServer()
    private val asked = mutableListOf<String>()
    private val sent = mutableListOf<Pair<RecordedRequest, String>>()
    private var collects = true
    private var status = 200
    private var on = true

    private val api by lazy { BinderyApi(server.url("/").toString(), "secret") }
    private fun log() = DiagnosticsLog(folder.root) { on }
    private val event get() = DiagnosticEvent("reading", 0, said("seconds" to 60, "low_power" to false, "brightness" to 0.5, "gone" to null))

    @Before fun start() {
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                if (request.method == "POST") {
                    sent += request to request.body!!.utf8()
                    return MockResponse.Builder().code(status).body("{}").build()
                }
                asked += request.target
                val telemetry = if (collects) ""","telemetry":{"otlp":"${server.url("/otlp")}"}""" else ""
                return MockResponse.Builder().body(
                    """{"api":{"version":"1.3"},"server":{"name":"T","version":"1"},"account":{"displayName":"Sam"},"device":{"id":"d"}$telemetry}""",
                ).build()
            }
        }
        server.start()
    }

    @After fun stop() = server.close()

    @Test fun `sends what is waiting to the collector, with no credential`() = runBlocking {
        val log = log()
        log.record(listOf(event))
        log.send(api)

        val (request, body) = sent.single()
        assertEquals("/otlp/v1/logs", request.target)
        assertNull(request.headers["Authorization"])
        assertFalse("secret" in body || "Sam" in body || "gone" in body)
        assertTrue(""""service.name","value":{"stringValue":"bindery-android"}""" in body)
        assertTrue("""{"key":"seconds","value":{"intValue":"60"}}""" in body)
        assertTrue("""{"key":"low_power","value":{"boolValue":false}}""" in body)
        assertTrue("""{"key":"brightness","value":{"doubleValue":0.5}}""" in body)
        assertTrue("""{"key":"occurred_at","value":{"stringValue":"1970-01-01T00:00:00Z"}}""" in body)
        // Stamped as sent, or Loki would drop it as too far behind.
        val stamp = Regex(""""timeUnixNano":"(\d+)000000"""").find(body)!!.groupValues[1].toLong()
        assertTrue(System.currentTimeMillis() - stamp in 0..60_000)
        assertTrue(log.waiting().isEmpty() && log().waiting().isEmpty())
    }

    @Test fun `asks nothing with nothing to send, and keeps it with nowhere to send it`() = runBlocking {
        collects = false
        val log = log()
        log.send(api)
        assertTrue(asked.isEmpty())
        log.record(listOf(event))
        log.send(api)
        assertEquals(1, log().waiting().size)
    }

    @Test fun `keeps what did not arrive, but not what never will`() = runBlocking {
        for ((answer, left) in listOf(503 to 1, 429 to 1, 404 to 1, 400 to 0)) {
            status = answer
            val log = log()
            log.clear()
            log.record(listOf(event))
            log.send(api)
            assertEquals("after $answer", left, log.waiting().size)
        }
    }

    @Test fun `notes and sends nothing when switched off`() = runBlocking {
        val log = log()
        log.record(listOf(event))
        on = false
        log.record(listOf(event))
        log.send(api)
        assertEquals(1, log.waiting().size)
        assertTrue(sent.isEmpty() && asked.isEmpty())
        log.clear()
        assertTrue(log().waiting().isEmpty())
        assertTrue(folder.root.listFiles()!!.isEmpty())
    }

    @Test fun `keeps the newest when nobody collects`() = runBlocking {
        val log = log()
        log.record(List(600) { DiagnosticEvent("n", it.toLong(), emptyMap()) })
        assertEquals(500, log.waiting().size)
        assertEquals(100L, log.waiting().first().at)
    }

    @Test fun `a crash is noted as the app goes, without its message`() = runBlocking {
        val before = Thread.getDefaultUncaughtExceptionHandler()
        try {
            var passedOn: Throwable? = null
            Thread.setDefaultUncaughtExceptionHandler { _, error -> passedOn = error }
            log().watchForCrashes()
            val error = IllegalStateException("in The Lamplighter's Almanac", RuntimeException("chapter one"))
            Thread.getDefaultUncaughtExceptionHandler()!!.uncaughtException(Thread.currentThread(), error)
            assertEquals(error, passedOn)
        } finally {
            Thread.setDefaultUncaughtExceptionHandler(before)
        }

        val log = log()
        log.noteExits(context)
        val crash = log.waiting().single()
        assertEquals("crash", crash.name)
        assertEquals("java.lang.IllegalStateException < java.lang.RuntimeException", crash.fields["exception"]?.content)
        assertTrue("DiagnosticsTest" in crash.fields["stack"]!!.content)
        assertFalse("Lamplighter" in crash.toString() || "chapter one" in crash.toString())
        log.noteExits(context)
        assertEquals("once", 1, log.waiting().size)
    }

    @Test fun `what Android says ended the app is noted once, and not from before it was asked`() = runBlocking {
        val manager = shadowOf(context.getSystemService(ActivityManager::class.java))
        fun exit(reason: Int, at: Long) = manager.addApplicationExitInfo(
            ShadowActivityManager.ApplicationExitInfoBuilder.newBuilder().setReason(reason).setTimestamp(at)
                .setImportance(ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND).setRss(204_800).build(),
        )
        exit(ApplicationExitInfo.REASON_ANR, 1000)
        val log = log()
        log.noteExits(context)
        assertTrue(log.waiting().isEmpty())

        exit(ApplicationExitInfo.REASON_LOW_MEMORY, 2000)
        exit(ApplicationExitInfo.REASON_USER_REQUESTED, 3000)
        log.noteExits(context)
        log.noteExits(context)
        assertEquals(said("reason" to "low_memory", "foreground" to true, "memory_mb" to 200), log.waiting().single().fields)
    }

    @Test fun `only the main thread of a dump is kept`() {
        val dump = """
            "Signal Catcher" daemon prio=10
              at other.Thread.run(Thread.java:1)

            "main" prio=5 tid=1 Blocked
              | group="main" sCount=1
              at app.bindery.Reader.open(Reader.kt:12)
              - waiting to lock <0x1> held by thread 9
              at android.os.Looper.loop(Looper.java:3)

            "worker" prio=5
              at other.Worker.run(Worker.java:1)
        """.trimIndent()
        assertEquals("at app.bindery.Reader.open(Reader.kt:12)\nat android.os.Looper.loop(Looper.java:3)", DiagnosticsLog.mainThread(dump.lineSequence()))
        assertNull(DiagnosticsLog.mainThread(emptySequence()))
    }

    @Test fun `a stretch of reading says what it cost`() {
        val stretch = ReadingStretch(1_000, Power(80, 3_000_000, charging = false), 500)
        stretch.touch(31_000, turned = true)
        stretch.touch(41_000)
        assertNull("a glance", stretch.ended(6_000, null, 500))
        assertEquals(
            said(
                "seconds" to 100L, "turns" to 1, "idle_seconds" to 60L, "battery_start" to 80, "battery_end" to 78,
                "battery_used_mah" to 61.5, "charging" to false, "app_cpu_seconds" to 1.25, "theme" to "dark",
            ),
            stretch.ended(101_000, Power(78, 2_938_500, charging = false), 1_750, "theme" to "dark")!!.fields,
        )
        assertNull("charging says nothing about drain", stretch.ended(101_000, Power(81, 3_100_000, charging = true), 0)!!.fields["battery_used_mah"])
    }
}
