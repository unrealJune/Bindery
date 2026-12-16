package app.bindery

import android.app.Application
import androidx.room.Room
import androidx.sqlite.db.SupportSQLiteOpenHelper
import androidx.sqlite.db.framework.FrameworkSQLiteOpenHelperFactory
import androidx.test.core.app.ApplicationProvider
import app.bindery.data.BinderyDb
import app.bindery.data.BookFiles
import app.bindery.data.DeviceDto
import app.bindery.data.AccountDto
import app.bindery.data.ApiDto
import app.bindery.data.HighlightRow
import app.bindery.data.PositionRow
import app.bindery.data.Prefs
import app.bindery.data.ServerDto
import app.bindery.data.SessionDto
import app.bindery.epub.Passage
import app.bindery.epub.Passages
import app.bindery.sync.SyncEngine
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import mockwebserver3.RecordedRequest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File

/** Highlights between this device and a server, over the real database and HTTP client. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class)
class HighlightTest {
    private val context = ApplicationProvider.getApplicationContext<Application>()
    private val db = Room.inMemoryDatabaseBuilder(context, BinderyDb::class.java).allowMainThreadQueries().build()
    private val prefs = Prefs(context)
    private val sync = SyncEngine(context, prefs, db, BookFiles(context))
    private val server = MockWebServer()
    private val sent = mutableListOf<String>()
    private val asked = mutableListOf<String>()

    private var post: (String) -> MockResponse = { answer("""{"results":[]}""") }
    private var page = """{"items":[],"cursor":"1","more":false}"""
    private var pageCode = 200

    private fun answer(body: String, code: Int = 200) = MockResponse.Builder().code(code).body(body).build()

    @Before fun pair() = runBlocking {
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                if (request.method == "POST") return request.body!!.utf8().let { sent += it; post(it) }
                asked += request.target
                return answer(page, pageCode)
            }
        }
        server.start()
        prefs.unpair()
        prefs.pair(
            server.url("/").toString().trimEnd('/'), "t",
            SessionDto(ApiDto("1.2"), ServerDto("Home", "1"), AccountDto("sam"), DeviceDto("d", "Pixel")),
        )
        Unit
    }

    @After fun stop() {
        server.close()
        db.close()
    }

    private fun row(id: String, modifiedAt: Long = 1_000, deleted: Boolean = false, dirty: Boolean = true) = HighlightRow(
        id, "b1", "the last lamp", null, "yellow", "before ", " after", "c.xhtml", 2, 0.5, 0.2, "Two", 1_000, modifiedAt, deleted, dirty,
    )

    private fun remote(id: String, text: String = "theirs", deleted: Boolean = false) =
        """{"id":"$id","bookId":"b1","text":"$text","note":null,"color":"blue","before":null,"after":null,
            "locator":{"href":null,"spineIndex":1,"progression":0.1,"totalProgression":0.1},"chapter":null,
            "createdAt":"2026-12-11T22:14:03Z","modifiedAt":"2026-12-12T08:01:40.123Z","deleted":$deleted}"""

    @Test fun `what was marked here is sent once, and each answer is acted on`() = runBlocking {
        listOf(row("new"), row("old"), row("gone", deleted = true), row("lost")).forEach { db.highlights().upsert(it) }
        post = {
            answer(
                """{"results":[{"id":"new","status":"stored"},{"id":"old","status":"superseded","highlight":${remote("old")}},
                    {"id":"gone","status":"not_found"},{"id":"lost","status":"not_found"}]}""",
            )
        }

        sync.pushReading()

        assertTrue(sent.single(), """"href":"c.xhtml"""" in sent.single() && """{"id":"gone","modifiedAt":"1970-01-01T00:00:01Z","deleted":true}""" in sent.single())
        assertEquals("theirs", db.highlights().find("old")?.text)
        assertNull(db.highlights().find("gone"))
        assertEquals("kept, though the server has nowhere to put it", "the last lamp", db.highlights().find("lost")?.text)
        assertEquals("and still to be sent", listOf("lost"), db.highlights().dirty().map { it.id })
        assertEquals(1, db.highlights().observeUnsent().first())

        // Its book is back on the shelf.
        post = { answer("""{"results":[{"id":"lost","status":"stored"}]}""") }
        sync.pushReading()
        assertTrue(db.highlights().dirty().isEmpty())

        sync.pushReading()
        assertEquals(2, sent.size)
    }

    @Test fun `a change made while the last one was being sent is still to be sent`() = runBlocking {
        db.highlights().upsert(row("a"))
        post = {
            runBlocking { db.highlights().upsert(row("a", modifiedAt = 2_000).copy(note = "thought of something")) }
            answer("""{"results":[{"id":"a","status":"stored"}]}""")
        }

        sync.pushReading()

        assertEquals("thought of something", db.highlights().dirty().single().note)
    }

    @Test fun `what was marked elsewhere arrives, from where the last sync stopped`() = runBlocking {
        db.highlights().upsert(row("mine"))
        db.highlights().upsert(row("removed", dirty = false))
        post = { answer("""{"results":[]}""") } // an answer that settles nothing leaves "mine" unsent
        page = """{"items":[${remote("new")},${remote("mine")},${remote("removed", deleted = true)}],"cursor":"77","more":false}"""

        sync.refreshHighlights()

        assertEquals("theirs", db.highlights().find("new")?.text)
        assertEquals("an unsent change is never overwritten", "the last lamp", db.highlights().find("mine")?.text)
        assertNull(db.highlights().find("removed"))

        sync.refreshHighlights()
        assertEquals(listOf("/client/v1/highlights", "/client/v1/highlights?since=77"), asked)
    }

    @Test fun `a server older than highlights costs nothing`() = runBlocking {
        db.highlights().upsert(row("a"))
        post = { answer("""{"error":"not_found"}""", 404) }
        pageCode = 404

        sync.refreshHighlights()

        assertEquals("a", db.highlights().dirty().single().id)
        assertNull("nothing anyone can do about it", sync.state.value.error)
        assertNull(prefs.highlightCursor())

        // Nor when there is nothing to send, and asking is what fails.
        db.highlights().clear()
        asked.clear()
        sync.refreshHighlights()
        assertEquals(1, asked.size)
        assertNull(prefs.highlightCursor())
    }

    @Test fun `highlights stopped on the way to the server are kept, and said to be`() = runBlocking {
        db.highlights().upsert(row("a"))
        post = { answer("404 page not found", 404) } // a proxy that lets only reading through
        page = """{"items":[${remote("new")}],"cursor":"77","more":false}"""

        sync.refreshHighlights()

        assertEquals("a", db.highlights().dirty().single().id)
        assertEquals("what others marked still arrives", "theirs", db.highlights().find("new")?.text)
        assertTrue(sync.state.value.error.orEmpty(), "can't be sent highlights" in sync.state.value.error.orEmpty())
    }

    @Test fun `a position that is refused does not hold back highlights`() = runBlocking {
        db.positions().upsert(PositionRow("b1", "c.xhtml", 0, 0.1, 0.1, readAt = 1_000, dirty = true))
        db.highlights().upsert(row("a"))
        pageCode = 400 // what anything but a POST is answered with here
        post = { answer("""{"results":[{"id":"a","status":"stored"}]}""") }

        sync.pushReading()

        assertTrue(db.highlights().dirty().isEmpty())
    }

    @Test fun `pairing again with the same server keeps what was written meanwhile`() = runBlocking {
        db.highlights().upsert(row("a"))
        sync.unpair(keepHighlights = true)
        assertEquals("a", db.highlights().dirty().single().id)
        sync.unpair()
        assertTrue(db.highlights().dirty().isEmpty())
    }

    @Test fun `a database from before highlights is brought up to date`() = runBlocking {
        val name = "migrate-${System.nanoTime()}.db"
        val schema = kotlinx.serialization.json.Json.parseToJsonElement(File("schemas/app.bindery.data.BinderyDb/1.json").readText())
        val entities = schema.let { it as kotlinx.serialization.json.JsonObject }["database"]!!
            .let { it as kotlinx.serialization.json.JsonObject }["entities"]!! as kotlinx.serialization.json.JsonArray
        FrameworkSQLiteOpenHelperFactory().create(
            SupportSQLiteOpenHelper.Configuration.builder(context).name(name).callback(object : SupportSQLiteOpenHelper.Callback(1) {
                override fun onCreate(db: androidx.sqlite.db.SupportSQLiteDatabase) = entities.forEach {
                    val entity = it as kotlinx.serialization.json.JsonObject
                    fun text(key: String) = (entity[key] as kotlinx.serialization.json.JsonPrimitive).content
                    db.execSQL(text("createSql").replace("\${TABLE_NAME}", text("tableName")))
                }
                override fun onUpgrade(db: androidx.sqlite.db.SupportSQLiteDatabase, old: Int, new: Int) = Unit
            }).build(),
        ).apply { writableDatabase }.close()

        // Room compares every table and index with what it expects, and throws if one differs.
        val upgraded = Room.databaseBuilder(context, BinderyDb::class.java, name).addMigrations(BinderyDb.ADD_HIGHLIGHTS).allowMainThreadQueries().build()
        upgraded.highlights().upsert(row("a"))
        assertEquals("a", upgraded.highlights().find("a")?.id)
        upgraded.close()
    }

    @Test fun `a passage is found in the chapter it moved to`() {
        val chapters = listOf("Foreword", "One: the lamps along the road went out", "Two", "the lamps along the road").map(Passages::squeeze)
        fun passage(id: String, text: String, at: Int) = Passage(id, text, null, at, 0.0, 0.0)

        val placed = Passages.place(
            listOf(
                passage("here", "the lamps\nalong", 1), passage("moved", "the lamps along the r­oad", 0),
                passage("short", "Two", 0), passage("edited", "a sentence the author took out", 1),
            ),
            chapters.size, { it.spineIndex }, chapters::get,
        )

        assertEquals(mapOf("here" to 1, "moved" to 1, "short" to null, "edited" to null), placed)
    }

    @Test fun `both apps find highlights with the same script`() =
        assertEquals(File("src/main/assets/reader/marks.js").readText(), File("../../apple/Bindery/Resources/marks.js").readText())
}
