package app.bindery

import app.bindery.data.BinderyApi
import app.bindery.data.BookDto
import app.bindery.data.PositionDto
import app.bindery.sync.toRow
import app.bindery.ui.reader.ReaderController
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SyncMappingTest {
    private val json = BinderyApi.json

    private fun book(sha: String = "ABC", extra: String = "") = json.decodeFromString<BookDto>(
        """{"id":"b1","revision":"r1","title":"Worm","sortTitle":"Worm","authors":["Wildbow"],
            "addedAt":"2026-08-20T18:12:09Z","updatedAt":"2026-12-06T04:00:11.5+00:00",
            "cover":{"href":"/client/v1/books/b1/cover"},
            "files":[{"format":"pdf","href":"/x.pdf"},
                     {"format":"epub","contentType":"application/epub+zip","sizeBytes":10,"sha256":"$sha","href":"/client/v1/books/b1/files/epub"}],
            "somethingNew":{"a":1} $extra}""",
    )

    @Test fun `a book from the server becomes a row, ignoring members this version does not know`() {
        val row = book().toRow(old = null, downloadAll = true)

        assertEquals("abc", row.remoteSha)
        assertEquals("/client/v1/books/b1/files/epub", row.fileHref)
        assertEquals("/client/v1/books/b1/cover", row.coverHref)
        assertTrue(row.wanted)
        assertTrue(row.needsDownload)
        assertFalse(row.isDownloaded)
        assertTrue(row.updatedAt > row.addedAt)
    }

    @Test fun `what the device knows survives a refresh, and a changed hash asks for the file again`() {
        val first = book().toRow(null, downloadAll = false)
        assertFalse("not wanted unless chosen", first.needsDownload)

        val held = first.copy(wanted = true, localSha = "abc", lastOpenedAt = 5, coverRevision = "r1", downloadFailed = true)
        val same = book().toRow(held, downloadAll = false)
        assertFalse(same.needsDownload)
        assertEquals(5L, same.lastOpenedAt)
        assertTrue("a failure of this same file is still a failure", same.downloadFailed)

        val updated = book(sha = "def").toRow(held, downloadAll = false)
        assertTrue(updated.needsDownload)
        assertTrue(updated.isDownloaded)
        assertFalse("a new file is a new chance", updated.downloadFailed)
    }

    @Test fun `a position without a locator is kept as a percentage`() {
        val kosync = json.decodeFromString<PositionDto>(
            """{"bookId":"b1","locator":null,"percentage":0.42,"readAt":"2026-12-11T22:14:03Z","device":{"id":"d","name":"Kobo"},"mine":false}""",
        ).toRow()!!

        assertTrue(kosync.approximate)
        assertEquals(0.42, kosync.totalProgression, 1e-9)
        assertEquals("Kobo", kosync.deviceName)

        val native = json.decodeFromString<PositionDto>(
            """{"bookId":"b1","locator":{"href":"a.xhtml","spineIndex":3,"progression":0.5,"totalProgression":0.2},
                "readAt":"2026-12-11T22:14:03Z","device":{"id":"d","name":"Pixel"},"mine":true}""",
        ).toRow()!!

        assertFalse(native.approximate)
        assertEquals(3, native.spineIndex)
        assertNull("this device's own position is not 'from another device'", native.deviceName)

        assertNull(json.decodeFromString<PositionDto>("""{"bookId":"b1","readAt":"x","device":{"id":"d"}}""").toRow())
    }

    @Test fun `addresses a person types become base urls`() {
        assertEquals("https://books.example.com/", BinderyApi.normalize("books.example.com/").toString())
        assertEquals("http://192.168.1.4:8080/", BinderyApi.normalize(" http://192.168.1.4:8080 ").toString())
        assertEquals("https://example.com/bindery", BinderyApi.normalize("https://example.com/bindery/").toString())
        assertNull(BinderyApi.normalize(""))
        assertNull(BinderyApi.normalize("not a url"))
        assertEquals(1, BinderyApi.majorOf("1.4"))
    }

    @Test fun `the reader's script goes at the end of a chapter's head, whatever shape the head is`() {
        fun inject(html: String) = ReaderController.inject(html.toByteArray()).decodeToString()

        val normal = inject("<html><head><title>t</title></head><body/></html>")
        assertTrue(normal.contains("reader.js\"></script></head>"))

        assertTrue(inject("<html><head/><body/></html>").contains("<head><meta"))
        assertTrue(inject("<html lang=\"en\"><body>x</body></html>").startsWith("<html lang=\"en\"><head><meta"))
        assertTrue(inject("just text").contains("<body>just text</body>"))

        val latin = "<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><html><head></head><body>café</body></html>"
        val converted = ReaderController.inject(latin.toByteArray(Charsets.ISO_8859_1)).decodeToString()
        assertTrue(converted.contains("café"))
        assertTrue(converted.contains("encoding=\"utf-8\""))
    }
}
