package io.biatec.authenticator

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** What LoginRedirectActivity passes on to AppAuth. Runs on the developer's machine: gradlew :app:testDebugUnitTest. */
class LoginAnswerTest {
    private fun accepted(address: String) = isLoginAnswer(address, BuildConfig.LOGIN_REDIRECTS)

    @Test
    fun theRegisteredReturnAddressesAreAccepted() {
        assertTrue(accepted("https://oidc.biatec.io/app/authenticator/callback?code=a&state=b"))
        assertTrue(accepted("https://stage.oidc.biatec.io/app/authenticator/callback?error=access_denied&state=b"))
        assertTrue(accepted("https://oidc.biatec.io/app/authenticator/callback"))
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
        )) assertFalse(address, accepted(address))
    }
}
