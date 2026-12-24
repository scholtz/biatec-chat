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

    @Test
    fun aQueryAppAuthCrashesOnIsRefused() {
        val callback = "https://oidc.biatec.io/app/authenticator/callback"
        for (query in listOf(
            "?state=", "?state", "?code=", "?code=a&state=", "?state=&state=b", "?state=#x",
            "?expires_in=x", "?token_type=", "?access_token=", "?id_token=",
            // A name written with an escape: AppAuth lists it by its plain name and then does not find it.
            "?code=a&state=b&%66oo=1",
            "?", "?&", "?code=a&&state=b",
        )) assertFalse(query, accepted(callback + query))
    }

    @Test
    fun whatAServerMaySendIsAccepted() {
        val callback = "https://oidc.biatec.io/app/authenticator/callback"
        for (query in listOf(
            "?code=a%2Fb%3D%3D&state=b-_.~&iss=https%3A%2F%2Foidc.biatec.io&session_state=x.y&scope=openid%20enroll-device",
            "?error=access_denied&error_description=&state=b",
            "?error=server_error",
            "?code=a=&state=b#_=_",
        )) assertTrue(query, accepted(callback + query))
    }
}
