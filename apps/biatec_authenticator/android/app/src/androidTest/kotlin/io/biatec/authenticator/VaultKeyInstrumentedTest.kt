package io.biatec.authenticator

import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.security.keystore.UserNotAuthenticatedException
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricPrompt
import androidx.fragment.app.FragmentActivity
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import javax.crypto.KeyGenerator

/**
 * T-281 / BCHAT-055 and BCHAT-080. Like ApprovalKeyInstrumentedTest: on a phone or an emulator with a strong biometric enrolled, no prompt is shown. It matters most on Android 9 and 10.
 */
@RunWith(AndroidJUnit4::class)
class VaultKeyInstrumentedTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val plugin = VaultPlugin(context)
    private val session = VaultSession.of(context)

    private class Capture : MethodChannel.Result {
        val latch = CountDownLatch(1)
        var value: Any? = null
        var errorCode: String? = null
        override fun success(result: Any?) { value = result; latch.countDown() }
        override fun error(code: String, message: String?, details: Any?) { errorCode = code; latch.countDown() }
        override fun notImplemented() { errorCode = "not_implemented"; latch.countDown() }
    }

    private fun call(method: String, args: Map<String, Any?>? = null): Capture {
        val c = Capture()
        plugin.onMethodCall(MethodCall(method, args), c)
        assertTrue("the plugin did not answer $method", c.latch.await(30, TimeUnit.SECONDS))
        return c
    }

    /** The key as the first releases made it on Android 9 and 10. */
    @Suppress("DEPRECATION")
    private fun makeOldKey() {
        val spec = KeyGenParameterSpec.Builder(VaultPlugin.SECRET_ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setUserAuthenticationRequired(true)
            .setInvalidatedByBiometricEnrollment(true)
            .setUserAuthenticationValidityDurationSeconds(30)
            .build()
        KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply { init(spec) }.generateKey()
    }

    @Before fun fresh() { call("deleteKeys") }
    @After fun clean() { call("deleteKeys") }

    @Test
    fun theOldKeyOfAndroid9And10IsRecognisedAndRemoved() {
        assertEquals(false, call("hasWeakKey").value)
        makeOldKey()
        assertEquals("the PIN opens it, so it is the weak kind (also after an update to Android 11 or later)", true, call("hasWeakKey").value)
        assertTrue(session.applies())
        assertNull(call("dropWeakKey").errorCode)
        assertEquals(false, call("hasWeakKey").value)
    }

    @Test
    fun aLostKeyIsNotReplacedBeforeItsSecretsAreGivenUp() {
        assumeTrue(Build.VERSION.SDK_INT < Build.VERSION_CODES.R)
        // As after a first release: secrets were sealed, and their weak key was dropped because the biometrics changed.
        session.markers.edit().putBoolean("secret", true).commit()
        assertEquals(true, call("secretLost").value)
        try {
            session.opening()
            fail("a new key was made over lost secrets")
        } catch (e: KeyPermanentlyInvalidatedException) {
            // As expected.
        }
        assertEquals(true, call("secretLost").value)
        call("deleteKeys")
        assertEquals(false, call("secretLost").value)
        assertTrue(session.opening().firstTime)
    }

    @Test
    fun theKeyThatWrapsTheVaultKeyWorksOnlyInsideABiometricPrompt() {
        val opening = session.opening()
        assertTrue(opening.firstTime)
        try {
            opening.cipher.doFinal(ByteArray(32))
            fail("the wrapping key was used without a biometric")
        } catch (e: Exception) {
            assertTrue("${e.cause ?: e}", e is UserNotAuthenticatedException || e is javax.crypto.IllegalBlockSizeException)
        }
        assertNull("nothing is open without a biometric", session.key())
    }

    @Test
    fun aFreshPhoneNeverMakesAWeakKey() {
        // No screen to ask on here, so sealing is refused; whatever key it made on the way is not the weak kind.
        call("seal", mapOf("purpose" to "secret", "data" to ByteArray(20), "aad" to ByteArray(4), "title" to "t", "cancel" to "c"))
        assertEquals(false, call("hasWeakKey").value)
    }

    @Test
    fun theBindingHoldsWhileTheEnrolledSetIsTheSame() {
        val binding = BiometricBinding(context)
        binding.accept()
        assertFalse(binding.changed())
        // Asking often must not use up the keystore's operations.
        repeat(40) { assertFalse(binding.changed()) }
    }

    @Test
    fun aRecordCannotBeSealedAgainWithoutTheOldKey() {
        assumeTrue(Build.VERSION.SDK_INT < Build.VERSION_CODES.R)
        val out = call("reseal", mapOf("purpose" to "secret", "data" to ByteArray(60), "aad" to ByteArray(4), "title" to "t", "cancel" to "c"))
        assertEquals("biometrics_changed", out.errorCode)
    }

    @Test
    fun aKeyThatDoesNotOpenRightAfterABiometricIsEnded() {
        // From Android 12 a key with a time window that a new fingerprint ended only says "not authenticated", for ever. Here the key says it because nobody touched the sensor.
        assumeTrue(Build.VERSION.SDK_INT >= Build.VERSION_CODES.R)
        val secret = mapOf("purpose" to "secret", "data" to ByteArray(20), "aad" to ByteArray(4), "title" to "t", "cancel" to "c")
        session.passedAt = -60_000L
        assertEquals("without a biometric just before, the user is asked", "auth_failed", call("seal", secret).errorCode)
        assertFalse(session.refuses())
        session.passed()
        assertTrue(session.refuses())
        assertEquals("biometrics_changed", call("seal", secret).errorCode)
        session.passedAt = -60_000L
    }

    /** A request for a prompt is always answered: one that stayed open would refuse every later one, and with it the way into the app. */
    @Test
    fun aPromptThatCannotBeShownOrIsClosedIsAnswered() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val start = Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        val activity = instrumentation.startActivitySync(start) as FragmentActivity
        val info = BiometricPrompt.PromptInfo.Builder().setTitle("t").setNegativeButtonText("c")
            .setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_STRONG).build()
        var closed = 0
        lateinit var prompt: BiometricPrompt
        fun show(asked: Int): Boolean {
            prompt = BiometricPrompt(activity, object : BiometricPrompt.AuthenticationCallback() {})
            return OpenPrompt.show(activity, prompt, info, null, asked) { closed++ }
        }
        try {
            instrumentation.runOnMainSync {
                assertTrue(show(OpenPrompt.cancels))
                OpenPrompt.cancel()
                assertEquals("closing answers the request", 1, closed)
                OpenPrompt.cancel()
                assertEquals("and only once", 1, closed)
                assertFalse("asked for before the lock", show(OpenPrompt.cancels - 1))
                assertTrue(show(OpenPrompt.cancels))
                OpenPrompt.passed()
                OpenPrompt.cancel()
                assertEquals("a lock does not take back what was confirmed", 1, closed)
                prompt.cancelAuthentication()
                // In the background BiometricPrompt drops the request without a word.
                instrumentation.callActivityOnSaveInstanceState(activity, Bundle())
                assertFalse(show(OpenPrompt.cancels))
            }
        } finally {
            // Android 10 fails when an activity ends while it is still closing the prompt.
            Thread.sleep(2000)
            instrumentation.runOnMainSync { activity.finish() }
        }
    }
}
