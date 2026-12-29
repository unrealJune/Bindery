package app.bindery

import app.bindery.data.BinderyApi
import app.bindery.data.NotAllowedException
import app.bindery.data.RefusedException
import app.bindery.data.SignIn
import app.bindery.data.SignInReturn
import app.bindery.data.UnauthorizedException
import app.bindery.data.sharedUrl
import kotlinx.coroutines.test.runTest
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/** Signing in through the browser and sending a shared link: docs/CLIENT-API.md §2.2 and §7. */
class SignInTest {
    private val server = MockWebServer()

    @Before fun start() = server.start()
    @After fun stop() = server.close()

    private fun address() = server.url("/").toString().trimEnd('/')
    private fun answer(code: Int, body: String = "{}") = server.enqueue(MockResponse.Builder().code(code).body(body).build())

    @Test fun `the challenge is the verifier's hash`() {
        // The worked example of RFC 7636, appendix B.
        val url = SignIn("https://b.example", "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", "s").url("Pixel 9")
        assertEquals("https://b.example/connect?name=Pixel+9&challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM&state=s", url)
    }

    @Test fun `every attempt is its own`() {
        val one = SignIn.start("https://b.example/")
        val two = SignIn.start("https://b.example/")
        assertNotEquals(one.verifier, two.verifier)
        assertNotEquals(one.state, two.state)
        assertTrue(one.verifier.matches(Regex("[A-Za-z0-9_-]{43,128}")))
        assertEquals("https://b.example", one.server)
    }

    @Test fun `only a whole return link is read`() {
        assertEquals(SignInReturn("c", "s"), SignInReturn.parse("bindery://signin?code=c&state=s"))
        for (link in listOf(null, "bindery://signin", "bindery://signin?code=c", "bindery://pair?code=c&state=s", "https://x/?code=c&state=s")) {
            assertNull(link, SignInReturn.parse(link))
        }
    }

    @Test fun `the code is traded with its verifier`() = runTest {
        answer(200, """{"token":"secret"}""")
        assertEquals("secret", BinderyApi.redeem(SignIn(address(), "v", "s"), "c"))
        val sent = server.takeRequest()
        assertEquals("/connect/token", sent.url.encodedPath)
        assertEquals("""{"code":"c","verifier":"v"}""", sent.body?.utf8())
        assertNull(sent.headers["Authorization"])
    }

    @Test fun `a shared link is sent with the device's token`() = runTest {
        answer(202, """{"id":"x"}""")
        BinderyApi(address(), "t").ingest("https://example.com/1")
        val sent = server.takeRequest()
        assertEquals("/client/v1/ingest", sent.url.encodedPath)
        assertEquals("Bearer t", sent.headers["Authorization"])
        assertEquals("""{"url":"https://example.com/1"}""", sent.body?.utf8())
    }

    @Test fun `being refused, not allowed, and unpaired are three things`() = runTest {
        suspend fun failure() = runCatching { BinderyApi(address(), "t").ingest("https://example.com/1") }.exceptionOrNull()
        answer(400, """{"error":"not_accepted","message":"No installed plugin claims that URL."}""")
        failure().let { assertTrue(it is RefusedException); assertEquals("No installed plugin claims that URL.", it?.message) }
        answer(403)
        assertTrue(failure() is NotAllowedException)
        answer(401)
        assertTrue(failure() is UnauthorizedException)
    }

    @Test fun `the link is found in whatever was shared`() {
        val url = "https://readwise.io/reader/shared/01abc"
        assertEquals(url, sharedUrl(url))
        assertEquals(url, sharedUrl("On Tides\n$url"))
        assertEquals(url, sharedUrl("Read this ($url)."))
        assertEquals("https://en.wikipedia.org/wiki/Tide_(sea)", sharedUrl("https://en.wikipedia.org/wiki/Tide_(sea)"))
        for (text in listOf(null, "", "no link here", "ftp://example.com", "https://")) assertNull(text, sharedUrl(text))
    }
}
