package app.bindery

import app.bindery.epub.ChapterText
import app.bindery.epub.Epub
import app.bindery.epub.search
import app.bindery.epub.tocAncestors
import app.bindery.epub.tocTree
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.IOException
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

class EpubTest {
    @get:Rule val folder = TemporaryFolder()

    private fun epub(files: Map<String, String>): File {
        val file = folder.newFile("book-${System.nanoTime()}.epub")
        ZipOutputStream(file.outputStream()).use { zip ->
            files.forEach { (name, content) ->
                zip.putNextEntry(ZipEntry(name))
                zip.write(content.toByteArray())
                zip.closeEntry()
            }
        }
        return file
    }

    private val container = """<?xml version="1.0"?>
        <container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0">
          <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
        </container>"""

    private fun chapter(text: String) = "<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>t</title></head><body><p>$text</p></body></html>"

    private fun epub3() = epub(
        mapOf(
            "META-INF/container.xml" to container,
            "OEBPS/content.opf" to """<?xml version="1.0"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>A Serial</dc:title></metadata>
                  <manifest>
                    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
                    <item id="c1" href="text/ch%201.xhtml" media-type="application/xhtml+xml"/>
                    <item id="c2" href="text/ch2.xhtml" media-type="application/xhtml+xml"/>
                    <item id="c3" href="text/ch3.xhtml" media-type="application/xhtml+xml"/>
                    <item id="css" href="style.css" media-type="text/css"/>
                  </manifest>
                  <spine><itemref idref="c1"/><itemref idref="c2"/><itemref idref="c3"/></spine>
                </package>""",
            "OEBPS/nav.xhtml" to """<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><body>
                <nav epub:type="toc"><ol>
                  <li><a href="text/ch%201.xhtml">One&nbsp;</a></li>
                  <li><a href="text/ch2.xhtml">Two</a><ol><li><a href="text/ch2.xhtml#part">Two, continued</a></li></ol></li>
                  <li><a href="text/ch3.xhtml">Three</a></li>
                </ol></nav></body></html>""",
            "OEBPS/text/ch 1.xhtml" to chapter("a".repeat(100)),
            "OEBPS/text/ch2.xhtml" to chapter("b".repeat(300)),
            "OEBPS/text/ch3.xhtml" to chapter("c".repeat(100)),
            "OEBPS/style.css" to "p { margin: 0 }",
        ),
    )

    @Test fun `reads the spine, the title and a nested table of contents`() {
        Epub.open(epub3()).use { book ->
            assertEquals("A Serial", book.title)
            assertEquals(listOf("OEBPS/text/ch 1.xhtml", "OEBPS/text/ch2.xhtml", "OEBPS/text/ch3.xhtml"), book.spine.map { it.href })
            assertEquals(listOf("One", "Two", "Two, continued", "Three"), book.toc.map { it.title })
            assertEquals(listOf(0, 1, 1, 2), book.toc.map { it.spineIndex })
            assertEquals("part", book.toc[2].fragment)
            assertEquals(1, book.toc[2].depth)
            assertEquals("Two, continued", book.chapterTitle(1))
        }
    }

    @Test fun `falls back to the ncx when there is no nav document`() {
        val file = epub(
            mapOf(
                "META-INF/container.xml" to container,
                "OEBPS/content.opf" to """<package xmlns="http://www.idpf.org/2007/opf" version="2.0">
                    <manifest>
                      <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
                      <item id="c1" href="one.html" media-type="application/xhtml+xml"/>
                    </manifest>
                    <spine toc="ncx"><itemref idref="c1"/></spine></package>""",
                "OEBPS/toc.ncx" to """<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/"><navMap>
                    <navPoint id="a"><navLabel><text>Prologue</text></navLabel><content src="one.html#p"/></navPoint>
                    </navMap></ncx>""",
                "OEBPS/one.html" to chapter("x"),
            ),
        )

        Epub.open(file).use { book ->
            assertEquals(1, book.toc.size)
            assertEquals("Prologue", book.toc[0].title)
            assertEquals("p", book.toc[0].fragment)
        }
    }

    @Test fun `progress through the book and back again agree`() {
        Epub.open(epub3()).use { book ->
            assertEquals(0.0, book.spine[0].start, 1e-9)
            assertEquals(1.0, book.spine.sumOf { it.weight }, 1e-9)
            assertTrue("the long chapter weighs most", book.spine[1].weight > book.spine[0].weight)

            val total = book.totalProgression(1, 0.5)
            val (index, within) = book.locate(total)
            assertEquals(1, index)
            assertEquals(0.5, within, 1e-9)
            assertEquals(2, book.locate(1.0).first)
        }
    }

    @Test fun `a locator finds its chapter by path even when the chapter has moved`() {
        Epub.open(epub3()).use { book ->
            // Written when ch3 was the second spine item; the file has since gained one before it.
            assertEquals(2 to 0.25, book.resolve("OEBPS/text/ch3.xhtml", 1, 0.25, 0.4, approximate = false))
            // A path the file no longer has: the index is the next best thing.
            assertEquals(1 to 0.25, book.resolve("OEBPS/gone.xhtml", 1, 0.25, 0.4, approximate = false))
            // Neither: the fraction of the whole book.
            assertEquals(book.locate(0.4), book.resolve(null, 99, 0.25, 0.4, approximate = false))
            // A position from a reader that only knows a percentage.
            assertEquals(book.locate(0.9), book.resolve(null, 0, 0.0, 0.9, approximate = true))
        }
    }

    @Test fun `serves files by path and knows what they are`() {
        Epub.open(epub3()).use { book ->
            val css = book.open("OEBPS/style.css")
            assertNotNull(css)
            assertEquals("text/css", css!!.mediaType)
            assertEquals("p { margin: 0 }", css.stream.use { it.readBytes().decodeToString() })
            assertNull(book.open("OEBPS/missing.png"))
            assertNull(book.open("../outside"))
        }
    }

    @Test fun `resolves relative and encoded paths`() {
        assertEquals("OEBPS/images/a b.png", Epub.resolvePath("OEBPS/text", "../images/a%20b.png"))
        assertEquals("OEBPS/text/c.xhtml", Epub.resolvePath("OEBPS/text", "./c.xhtml#frag"))
        assertEquals("a+b.xhtml", Epub.resolvePath("", "a+b.xhtml"))
    }

    @Test(expected = IOException::class)
    fun `a zip that is not an epub is refused with a reason`() {
        Epub.open(epub(mapOf("hello.txt" to "hi")))
    }

    @Test fun `the contents nest as the book nests them`() {
        Epub.open(epub3()).use { book ->
            val tree = book.tocTree
            assertEquals(listOf("One", "Two", "Three"), tree.map { it.entry.title })
            assertEquals(listOf("Two, continued"), tree[1].children.map { it.entry.title })
            assertTrue(tree[0].children.isEmpty())
            assertEquals(listOf(1), book.tocAncestors(2))
            assertEquals(emptyList<Int>(), book.tocAncestors(3))
        }
    }

    @Test fun `chapter text has no markup and one space between words`() {
        val text = ChapterText.plain(
            "<html><head><title>no</title><style>p{}</style></head><body><h1>Title</h1><p>One two\n  three&amp;<script>x()</script></p><p>four</p></body></html>",
        )
        assertEquals("Title One two three& four", text)
    }

    @Test fun `search finds every match in reading order, case ignored`() = runTest {
        Epub.open(epub3()).use { book ->
            assertEquals(emptyList<Any>(), book.search("b"))
            val hits = book.search("BBB", limit = 1000)
            assertTrue(hits.all { it.spineIndex == 1 })
            assertEquals(100, hits.size) // 300 b's; matches don't overlap
            assertEquals(listOf(0, 1, 2), hits.take(3).map { it.occurrence })
            val first = hits[0]
            assertEquals("bbb", first.snippet.substring(first.match))
            assertEquals(5, book.search("bbb", limit = 5).size)
        }
    }
}
