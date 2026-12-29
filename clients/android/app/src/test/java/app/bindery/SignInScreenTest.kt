package app.bindery

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.test.core.app.ApplicationProvider
import androidx.work.Configuration
import androidx.work.WorkManager
import app.bindery.data.SignIn
import app.bindery.data.SignInReturn
import app.bindery.ui.pair.PairScreen
import app.bindery.ui.share.ShareState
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
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

class StartedApp : BinderyApp() {
    override fun onCreate() {
        if (!WorkManager.isInitialized()) WorkManager.initialize(this, Configuration.Builder().build())
        super.onCreate()
    }
}

/** The browser coming back, through the real screen and what it stores. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = StartedApp::class)
class SignInScreenTest {
    @get:Rule val compose = createComposeRule()

    private val server = MockWebServer()
    private val graph get() = ApplicationProvider.getApplicationContext<BinderyApp>().graph
    private fun address() = server.url("/").toString().trimEnd('/')

    @Before fun start() {
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest) = when (request.url.encodedPath) {
                "/connect/token" -> answer(200, """{"token":"secret"}""")
                "/client/v1/" -> answer(
                    200,
                    """{"api":{"version":"1.3"},"server":{"name":"Home","version":"1"},"account":{"displayName":"sam"},
                        "device":{"id":"d","name":"Pixel","canAddBooks":true},"capabilities":["ingest"]}""",
                )
                "/client/v1/ingest" -> answer(202, """{"id":"x"}""")
                else -> answer(500, "{}")
            }
        }
        server.start()
        forget()
    }

    /** The settings file is shared by every test in the process, whoever wrote to it last. */
    private fun forget() = runBlocking {
        graph.prefs.unpair()
        graph.prefs.setSignIn(null)
    }

    @After fun stop() {
        server.close()
        forget()
    }

    private fun answer(code: Int, body: String) = MockResponse.Builder().code(code).body(body).build()

    /** As MainActivity does it: handling the answer clears it, while the work is still going. */
    private fun comeBack(answer: SignInReturn): () -> Boolean {
        var signedIn by mutableStateOf<SignInReturn?>(answer)
        var paired = false
        compose.setContent { PairScreen(signedIn, false, {}, { signedIn = null }, { paired = true }) }
        return { paired }
    }

    @Test fun `coming back pairs the device, and it can add books`() {
        runBlocking { graph.prefs.setSignIn(SignIn(address(), "v", "s")) }
        val paired = comeBack(SignInReturn("c", "s"))
        compose.waitUntil(10_000) { paired() }

        runBlocking {
            val pairing = graph.prefs.pairingNow()!!
            assertEquals(listOf(address(), "secret", "sam"), listOf(pairing.serverUrl, pairing.token, pairing.accountName))
            assertTrue(pairing.canAddBooks)
            assertNull(graph.prefs.signInNow())
            assertEquals(ShareState.Sent, send(graph.prefs, "https://example.com/1"))
        }
    }

    @Test fun `an answer to a question this app did not ask is ignored`() {
        runBlocking { graph.prefs.setSignIn(SignIn(address(), "v", "s")) }
        comeBack(SignInReturn("c", "other"))
        compose.waitUntil(10_000) { runCatching { compose.onNodeWithText("wasn't started here", substring = true).assertExists() }.isSuccess }
        runBlocking { assertNull(graph.prefs.pairingNow()) }
        assertEquals(0, server.requestCount)
    }
}
