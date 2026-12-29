package app.bindery.data

import java.net.URLDecoder
import java.net.URLEncoder
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64

/**
 * One attempt to sign in through the browser (docs/CLIENT-API.md §2.2), kept from opening the
 * page until the browser comes back. The person signs in exactly as they do on the web; what
 * this device ends up holding is a Bindery token, never one from their identity provider.
 */
data class SignIn(val server: String, val verifier: String, val state: String) {

    /** The page to open in the person's own browser. */
    fun url(deviceName: String): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(verifier.toByteArray(Charsets.US_ASCII))
        return "$server/connect?name=${URLEncoder.encode(deviceName, "UTF-8")}&challenge=${encode(digest)}&state=$state"
    }

    companion object {
        fun start(server: String, random: SecureRandom = SecureRandom()) =
            SignIn(server.trimEnd('/'), encode(ByteArray(48).also(random::nextBytes)), encode(ByteArray(24).also(random::nextBytes)))

        private fun encode(bytes: ByteArray) = Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)
    }
}

/** What `bindery://signin?code=…&state=…` carried. Worth nothing without the verifier it answers. */
data class SignInReturn(val code: String, val state: String) {
    companion object {
        fun parse(link: String?): SignInReturn? {
            val query = link?.trim()?.takeIf { it.startsWith("bindery://signin?") }?.substringAfter('?') ?: return null
            val values = query.split('&').associate { pair ->
                pair.substringBefore('=') to runCatching { URLDecoder.decode(pair.substringAfter('=', ""), "UTF-8") }.getOrDefault("")
            }
            val code = values["code"]?.takeIf { it.isNotBlank() && it.length <= 200 } ?: return null
            val state = values["state"]?.takeIf { it.isNotBlank() && it.length <= 200 } ?: return null
            return SignInReturn(code, state)
        }
    }
}

/** The address in shared text. Apps send a bare link, or a title and a link, or a sentence. */
fun sharedUrl(text: String?): String? =
    Regex("""https?://[^\s<>"]+""", RegexOption.IGNORE_CASE).find(text.orEmpty())?.value
        ?.trimEnd('.', ',', ';', ':', '!', '?', '\'', '”', '’', '…')
        // A bracket belongs to the address only if the address opened it.
        ?.let { if (it.endsWith(')') && '(' !in it) it.trimEnd(')') else it }
        ?.takeIf { it.substringAfter("://").isNotEmpty() }
