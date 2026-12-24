package io.biatec.authenticator

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** What LoginRedirectActivity passes on to AppAuth. Runs on the developer's machine: gradlew :app:testDebugUnitTest. */
class LoginAnswerTest {
    private val callback = "https://oidc.biatec.io/app/authenticator/callback"

    private fun answer(address: String) = loginAnswer(address, BuildConfig.LOGIN_REDIRECTS)

    private fun accepted(address: String) = answer(address) == address

    @Test
    fun theRegisteredReturnAddressesAreAccepted() {
        assertTrue(accepted("https://oidc.biatec.io/app/authenticator/callback?code=a&state=b"))
        assertTrue(accepted("https://stage.oidc.biatec.io/app/authenticator/callback?error=access_denied&state=b"))
        // A debug build, which this test runs with, has the custom scheme too.
        assertTrue(accepted("io.biatec.authenticator:/oauth2redirect?code=a&state=b"))
    }

    @Test
    fun anythingElseIsRefused() {
        for (address in listOf(
            "",
            // Opaque addresses: AppAuth would crash on them.
            "mailto:x",
            "io.biatec.authenticator:x",
            "https:oidc.biatec.io/app/authenticator/callback?code=a",
            // Another scheme, host, port, user or path.
            "http://oidc.biatec.io/app/authenticator/callback?code=a",
            "https://evil.example/app/authenticator/callback?code=a",
            "https://oidc.biatec.io.evil.example/app/authenticator/callback?code=a",
            "https://oidc.biatec.io@evil.example/app/authenticator/callback?code=a",
            "https://oidc.biatec.io:444/app/authenticator/callback?code=a",
            "https://oidc.biatec.io/app/authenticator/callbacks?code=a",
            "https://oidc.biatec.io/app/authenticator/callback/x?code=a",
            "https://oidc.biatec.io/?u=https://oidc.biatec.io/app/authenticator/callback?code=a",
            "io.biatec.authenticator://evil/oauth2redirect?code=a",
            "io.biatec.authenticator:/other?code=a",
        )) assertNull(address, answer(address))
    }

    @Test
    fun anAddressWithoutAnAnswerIsRefused() {
        for (query in listOf("", "?", "?&", "?state=b", "?code", "?code=", "?error=&state=b", "?code=#x", "#code=a", "?%63ode=a", "?codes=a"))
            assertNull(query, answer(callback + query))
    }

    @Test
    fun onlyWhatALoginNeedsIsPassedOn() {
        // Each of the dropped parameters makes AppAuth throw while a sign-in waits.
        for (extra in listOf("state=", "state", "expires_in=x", "token_type=", "access_token=", "id_token=", "scope=+a", "scope=%20a", "%66oo=1", "", "x[]=1"))
            for (query in listOf("code=a&state=b&$extra", "$extra&code=a&state=b"))
                assertEquals(query, "$callback?code=a&state=b", answer("$callback?$query"))
        assertEquals("$callback?code=a", answer("$callback?code=a&state=#x"))
    }

    @Test
    fun theAnswerStaysAsItWasWritten() {
        for (query in listOf("code=a%2Fb%3D%3D&state=b-_.~+c", "code=a=&state=b", "error=access_denied&error_description=No%20%C5%BEiados%C5%A5&state=b", "error=server_error"))
            assertEquals("$callback?$query", answer("$callback?$query"))
    }
}
