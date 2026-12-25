package io.biatec.authenticator

import android.content.Context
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
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import java.security.KeyStore
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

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

    private val lockMarkers = context.getSharedPreferences("biatec_lock_markers", Context.MODE_PRIVATE)
    private val keystore = PerUseKey.open

    @Before fun fresh() { call("deleteKeys"); lockMarkers.edit().clear().commit() }

    @After fun clean() {
        PerUseKey.open = keystore
        session.windowMs = VaultSession.WINDOW_MS
        session.passedAt = -60_000L
        call("deleteKeys")
        lockMarkers.edit().clear().commit()
    }

    private val secret = mapOf("purpose" to "secret", "data" to ByteArray(20), "aad" to ByteArray(4), "title" to "t", "cancel" to "c")

    // What a biometric prompt hands back, without one: the wrapping key is here a key in memory.
    private val wrapping = SecretKeySpec(ByteArray(32) { 7 }, "AES")

    private fun firstOpening(asked: Int = OpenPrompt.cancels) =
        VaultSession.Opening(PerUseKey.newCipher().apply { init(Cipher.ENCRYPT_MODE, wrapping) }, true, asked).also { session.first = it }

    private fun laterOpening(asked: Int = OpenPrompt.cancels): VaultSession.Opening {
        val nonce = wrappedFile.readBytes().copyOfRange(0, 12)
        return VaultSession.Opening(PerUseKey.newCipher().apply { init(Cipher.DECRYPT_MODE, wrapping, GCMParameterSpec(128, nonce)) }, false, asked)
    }

    private val wrappedFile = File(context.noBackupFilesDir, VaultSession.WRAPPED_FILE)

    private fun lock() = InstrumentationRegistry.getInstrumentation().runOnMainSync { OpenPrompt.cancel(); session.end() }

    /** The two ways a keystore gives no answer: Android 12 and later throw, Android 9 to 11 say that nothing is there. */
    private fun withoutKeystore(check: (String) -> Unit) {
        val nothing = KeyStore.getInstance(KeyStore.getDefaultType()).apply { load(null) }
        for ((how, open) in listOf<Pair<String, () -> KeyStore>>("throws" to { throw java.security.KeyStoreException() }, "finds nothing" to { nothing })) {
            PerUseKey.open = open
            try { check(how) } finally { PerUseKey.open = keystore }
        }
    }

    @Test
    fun theOldKeyOfAndroid9And10IsRecognisedAndRemoved() {
        assertEquals(false, call("hasWeakKey").value)
        makeOldKey()
        assertEquals("the PIN opens it, so it is the weak kind (also after an update to Android 11 or later)", true, call("hasWeakKey").value)
        assertTrue(session.applies())
        assertNull(call("dropWeakKey", mapOf("sealedAgain" to false)).errorCode)
        assertEquals(false, call("hasWeakKey").value)
    }

    @Test
    fun theOldKeyStaysUntilTheNewOneIsOnTheDisk() {
        makeOldKey()
        session.opening()
        assertEquals("keystore_error", call("dropWeakKey", mapOf("sealedAgain" to true)).errorCode)
        assertEquals(true, call("hasWeakKey").value)
        session.opened(firstOpening())
        assertNull(call("dropWeakKey", mapOf("sealedAgain" to true)).errorCode)
        assertEquals(false, call("hasWeakKey").value)
    }

    @Test
    fun aVaultKeyThatCannotBeSavedIsNotUsed() {
        val dir = context.noBackupFilesDir
        session.opening()
        assertTrue(dir.setWritable(false, false))
        try {
            session.opened(firstOpening())
            fail("a key that is only in memory was accepted")
        } catch (e: KeystoreUnavailable) {
            // As expected.
        } finally {
            dir.setWritable(true, true)
        }
        assertNull(session.key())
        assertFalse(session.isStored())
        assertTrue("the next prompt starts again", session.opening().firstTime)
        assertFalse(session.isStored())
    }

    @Test
    fun theVaultKeyLeavesTheMemoryByItself() {
        session.windowMs = 500
        session.opened(firstOpening())
        val key = session.key()!!.encoded
        assertTrue(session.isStored())
        Thread.sleep(1500)
        assertFalse("nobody asked for it", session.holdsKey)
        assertNull(session.key())

        session.windowMs = VaultSession.WINDOW_MS
        session.opened(laterOpening())
        assertArrayEquals(key, session.key()!!.encoded)
        lock()
        assertFalse(session.holdsKey)
    }

    @Test
    fun aBiometricFromBeforeTheLockOpensNothing() {
        val before = firstOpening()
        lock()
        session.opened(before)
        assertFalse(session.holdsKey)
        assertFalse(session.isStored())
        session.opened(firstOpening())
        val later = laterOpening()
        lock()
        session.opened(later)
        assertFalse(session.holdsKey)
    }

    @Test
    fun aQuestionDeletesNothing() {
        val binding = BiometricBinding(context)
        makeOldKey()
        session.markers.edit().putBoolean("secret", true).commit()
        assertEquals(EnrolledSet.SAME, binding.check())
        assertEquals(true, call("hasWeakKey").value)
        // The app's own key says that the set changed.
        binding.accept()
        PerUseKey.delete(BiometricBinding.ALIAS)
        assertEquals(EnrolledSet.CHANGED, binding.check())
        assertEquals(true, call("secretLost").value)
        assertEquals("only the user gives the old key up", true, call("hasWeakKey").value)
    }

    @Test
    fun aKeystoreThatDoesNotAnswerIsNotAChange() {
        val binding = BiometricBinding(context)
        makeOldKey()
        binding.accept()
        withoutKeystore { how ->
            assertEquals(how, EnrolledSet.UNCLEAR, binding.check())
            assertEquals(how, "keystore_error", call("secretLost").errorCode)
            assertEquals(how, "keystore_error", call("dropWeakKey", mapOf("sealedAgain" to true)).errorCode)
        }
        lockMarkers.edit().clear().commit()
        withoutKeystore { how ->
            assertFalse(how, binding.arm())
            assertTrue("$how: nothing is noted", lockMarkers.all.isEmpty())
        }
        assertEquals(EnrolledSet.SAME, binding.check())
        assertEquals(true, call("hasWeakKey").value)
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
        assertEquals(EnrolledSet.SAME, binding.check())
        // Asking often must not use up the keystore's operations.
        repeat(40) { assertEquals(EnrolledSet.SAME, binding.check()) }
    }

    @Test
    fun aRecordCannotBeSealedAgainWithoutTheOldKey() {
        assumeTrue(Build.VERSION.SDK_INT < Build.VERSION_CODES.R)
        val out = call("reseal", mapOf("purpose" to "secret", "data" to ByteArray(60), "aad" to ByteArray(4), "title" to "t", "cancel" to "c"))
        assertEquals("biometrics_changed", out.errorCode)
    }

    @Test
    fun aKeyThatDoesNotOpenRightAfterABiometricIsNotTakenForAnEndedOne() {
        // From Android 12 a key that a new fingerprint ended and one that waits for the phone to be unlocked properly both only say "not authenticated". Here the key says it because nobody
        // touched the sensor, so a key just made says it too.
        assumeTrue(Build.VERSION.SDK_INT >= Build.VERSION_CODES.R)
        val binding = BiometricBinding(context)
        session.passedAt = -60_000L
        assertEquals("without a biometric just before, the user is asked", "auth_failed", call("seal", secret).errorCode)
        assertFalse(session.opensNow())
        session.passed()
        assertFalse(session.isEnded())
        assertEquals("not_opening", call("seal", secret).errorCode)
        assertEquals(false, call("secretLost").value)
        assertFalse("the app stays closed", binding.arm())
        assertTrue("and nothing is noted", lockMarkers.all.isEmpty())
        assertEquals(EnrolledSet.SAME, binding.check())
    }

    /** A request for a prompt is always answered: one that stayed open would refuse every later one, and with it the way into the app. */
    @Test
    fun everyRequestForAPromptIsAnswered() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val start = Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        val activity = instrumentation.startActivitySync(start) as FragmentActivity
        val info = BiometricPrompt.PromptInfo.Builder().setTitle("t").setNegativeButtonText("c")
            .setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_STRONG).build()
        val answers = CopyOnWriteArrayList<String>()
        fun show(name: String, asked: Int = OpenPrompt.cancels) = OpenPrompt.show(activity, info, null, asked, object : BiometricPrompt.AuthenticationCallback() {
            override fun onAuthenticationError(code: Int, message: CharSequence) { answers += "$name error" }
        }) { busy -> answers += if (busy) "$name busy" else "$name closed" }
        fun main(block: () -> Unit) = instrumentation.runOnMainSync(block)
        try {
            // The app itself may ask as it starts.
            Thread.sleep(3000)
            main { OpenPrompt.cancel() }
            Thread.sleep(3500)
            main { show("first"); show("second") }
            assertEquals("the one that is open stays", listOf("second busy"), answers)
            main { OpenPrompt.cancel(); OpenPrompt.cancel() }
            assertEquals("closing answers it, once", listOf("second busy", "first closed"), answers)
            main { show("early", OpenPrompt.cancels - 1) }
            assertEquals("asked for before the lock", "early closed", answers.last())
            // Asked for while the first is still being taken down: it waits, and opens.
            main { show("third") }
            Thread.sleep(4000)
            assertEquals(3, answers.size)
            main { show("fourth") }
            assertEquals("fourth busy", answers.last())
            main { OpenPrompt.cancel() }
            assertEquals("third closed", answers.last())
            main {
                // In the background BiometricPrompt drops the request without a word.
                instrumentation.callActivityOnSaveInstanceState(activity, Bundle())
                show("hidden")
            }
            assertEquals("hidden closed", answers.last())
            assertEquals(6, answers.size)
        } finally {
            // Android 10 fails when an activity ends while it is still closing the prompt.
            Thread.sleep(2000)
            main { activity.finish() }
        }
    }
}
