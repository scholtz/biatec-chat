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
import java.io.InputStream
import java.io.OutputStream
import java.security.Key
import java.security.KeyStore
import java.security.KeyStoreSpi
import java.security.UnrecoverableKeyException
import java.security.cert.Certificate
import java.util.Collections
import java.util.Date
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

    /** A keystore that answers for every key but [broken], as when the entry of that one is damaged. */
    private fun withoutAnswerFor(broken: String, block: () -> Unit) {
        val real = keystore()
        val spi = object : KeyStoreSpi() {
            override fun engineGetKey(alias: String, password: CharArray?): Key? = if (alias == broken) throw UnrecoverableKeyException("damaged") else real.getKey(alias, password)
            override fun engineContainsAlias(alias: String) = real.containsAlias(alias)
            override fun engineDeleteEntry(alias: String) = real.deleteEntry(alias)
            override fun engineGetCertificateChain(alias: String): Array<Certificate>? = real.getCertificateChain(alias)
            override fun engineGetCertificate(alias: String): Certificate? = real.getCertificate(alias)
            override fun engineGetCreationDate(alias: String): Date? = real.getCreationDate(alias)
            override fun engineSetKeyEntry(alias: String, key: Key, password: CharArray?, chain: Array<Certificate>?) = throw UnsupportedOperationException()
            override fun engineSetKeyEntry(alias: String, key: ByteArray, chain: Array<Certificate>?) = throw UnsupportedOperationException()
            override fun engineSetCertificateEntry(alias: String, cert: Certificate) = throw UnsupportedOperationException()
            override fun engineAliases() = Collections.enumeration(real.aliases().toList())
            override fun engineSize() = real.size()
            override fun engineIsKeyEntry(alias: String) = real.isKeyEntry(alias)
            override fun engineIsCertificateEntry(alias: String) = false
            override fun engineGetCertificateAlias(cert: Certificate): String? = null
            override fun engineStore(stream: OutputStream?, password: CharArray?) = Unit
            override fun engineLoad(stream: InputStream?, password: CharArray?) = Unit
        }
        PerUseKey.open = { object : KeyStore(spi, null, "test") {}.apply { load(null) } }
        try { block() } finally { PerUseKey.open = keystore }
    }

    @Test
    fun theNoteOfAChangeStaysUntilTheOldKeysAreGone() {
        // The first start after the update: the old weak key, and an approval key that the new finger ended.
        makeOldKey()
        session.markers.edit().putBoolean("secret", true).commit()
        context.getSharedPreferences("biatec_device_key_markers", Context.MODE_PRIVATE).edit().putBoolean("approval_created", true).commit()
        assertEquals(EnrolledSet.CHANGED, BiometricBinding(context).check())
        assertTrue("a question notes nothing", lockMarkers.all.isEmpty())
        // The biometric of whoever goes on, then the device keys go; the app may be closed after each step.
        assertTrue(BiometricBinding(context).arm())
        val released = Capture()
        KeystorePlugin(context).onMethodCall(MethodCall("deleteKeys", null), released)
        assertTrue(released.latch.await(30, TimeUnit.SECONDS))
        assertNull(released.errorCode)
        assertEquals(EnrolledSet.CHANGED, BiometricBinding(context).check())
        assertEquals(true, call("secretLost").value)
        // The new set does not become the known one while the old key would open the codes to it.
        try {
            BiometricBinding(context).accept()
            fail("accepted with the old key still there")
        } catch (e: KeystoreUnavailable) {
            // As expected.
        }
        assertEquals(EnrolledSet.CHANGED, BiometricBinding(context).check())
        assertEquals(true, call("hasWeakKey").value)
        call("deleteKeys")
        assertEquals("the codes are gone, the new set is not accepted yet", EnrolledSet.CHANGED, BiometricBinding(context).check())
        BiometricBinding(context).accept()
        assertEquals(EnrolledSet.SAME, BiometricBinding(context).check())
        assertEquals(mapOf(BiometricBinding.ARMED to true), lockMarkers.all)
    }

    @Test
    fun aVaultKeyThatOpensSettlesABrokenKeyOfTheApp() {
        val binding = BiometricBinding(context)
        binding.accept()
        session.opening()
        session.opened(firstOpening())
        val opening = laterOpening()
        lock()
        withoutAnswerFor(BiometricBinding.ALIAS) {
            assertEquals(EnrolledSet.UNCLEAR, binding.check())
            assertFalse("no proof: nothing was opened", binding.arm())
            assertFalse("a prompt from before the lock proves nothing", binding.arm(opening))
            assertFalse("a key made for this prompt proves nothing", binding.arm(firstOpening()))
            val other = VaultSession.Opening(PerUseKey.newCipher().apply {
                init(Cipher.DECRYPT_MODE, SecretKeySpec(ByteArray(32), "AES"), GCMParameterSpec(128, wrappedFile.readBytes().copyOfRange(0, 12)))
            }, false)
            assertFalse("a key that does not open the vault proves nothing", binding.arm(other))
            assertEquals("nothing was changed or noted", mapOf(BiometricBinding.ARMED to true), lockMarkers.all)
            assertFalse(session.holdsKey)
            // Gone, so that a working one can only be a new one.
            PerUseKey.delete(BiometricBinding.ALIAS)
            assertTrue(binding.arm(laterOpening()))
            assertTrue(session.holdsKey)
        }
        assertTrue(binding.armed)
        assertEquals(EnrolledSet.SAME, binding.check())
    }

    @Test
    fun theOldWeakKeyDoesNotSettleABrokenKeyOfTheApp() {
        val binding = BiometricBinding(context)
        makeOldKey()
        session.markers.edit().putBoolean("secret", true).commit()
        binding.accept()
        withoutAnswerFor(BiometricBinding.ALIAS) {
            assertFalse(binding.arm())
            session.passed()
            assertFalse(binding.arm(firstOpening()))
            assertEquals(mapOf(BiometricBinding.ARMED to true), lockMarkers.all)
            assertEquals(true, call("hasWeakKey").value)
        }
        assertEquals(EnrolledSet.SAME, binding.check())
    }

    @Test
    fun aVaultKeyMadeWhileTheSetWasChangedProvesNothing() {
        val binding = BiometricBinding(context)
        binding.accept()
        // The "biometrics changed" screen: a backup is restored into a new vault, and the app is closed before the new set is accepted.
        PerUseKey.delete(BiometricBinding.ALIAS)
        assertEquals(EnrolledSet.CHANGED, binding.check())
        session.opening()
        session.opened(firstOpening())
        lock()
        withoutAnswerFor(BiometricBinding.ALIAS) {
            assertEquals(EnrolledSet.UNCLEAR, binding.check())
            assertFalse("it was made for whoever is enrolled now", binding.arm(laterOpening()))
        }
        assertEquals(EnrolledSet.CHANGED, binding.check())
        binding.accept()
        withoutAnswerFor(BiometricBinding.ALIAS) { assertTrue("accepted by the user", binding.arm(laterOpening())) }
    }

    @Test
    fun aVaultKeyMadeBesideTheOldWeakKeyProvesNothingUntilTheSetIsKnown() {
        val binding = BiometricBinding(context)
        makeOldKey()
        binding.accept()
        session.opening()
        session.opened(firstOpening())
        assertNull(call("dropWeakKey", mapOf("sealedAgain" to true)).errorCode)
        lock()
        withoutAnswerFor(BiometricBinding.ALIAS) { assertFalse(binding.arm(laterOpening())) }
        assertEquals(EnrolledSet.SAME, binding.check())
        assertTrue("the app's own key says that the set is the known one", binding.arm())
        withoutAnswerFor(BiometricBinding.ALIAS) { assertTrue(binding.arm(laterOpening())) }
    }

    @Test
    fun anOpenedValueIsWipedAfterTheAnswer() {
        val words = mapOf("purpose" to "metadata", "aad" to ByteArray(4), "title" to "t", "cancel" to "c")
        val sealed = call("seal", words + ("data" to ByteArray(20) { 7 })).value
        var answered: ByteArray? = null
        var kept: ByteArray? = null
        val latch = CountDownLatch(1)
        plugin.onMethodCall(MethodCall("open", words + ("data" to sealed)), object : MethodChannel.Result {
            override fun success(result: Any?) { answered = result as ByteArray; kept = answered!!.copyOf(); latch.countDown() }
            override fun error(code: String, message: String?, details: Any?) { latch.countDown() }
            override fun notImplemented() { latch.countDown() }
        })
        assertTrue(latch.await(30, TimeUnit.SECONDS))
        InstrumentationRegistry.getInstrumentation().waitForIdleSync()
        assertArrayEquals(ByteArray(20) { 7 }, kept)
        assertArrayEquals(ByteArray(20), answered)
    }

    @Test
    fun erasingEverythingLeavesNothingOfTheLockTheVaultOrTheService() {
        val binding = BiometricBinding(context)
        binding.accept()
        session.opening()
        session.opened(firstOpening())
        File(wrappedFile.path + ".new").writeBytes(ByteArray(3))
        StayConnectedPrefs(context).apply { enabled = true; active = true; title = "t"; batteryOffered = true }
        call("deleteKeys")
        binding.forget()
        val c = Capture()
        InstrumentationRegistry.getInstrumentation().runOnMainSync { StayConnectedPlugin(context).onMethodCall(MethodCall("forget", null), c) }
        assertTrue(c.latch.await(30, TimeUnit.SECONDS))
        assertNull(c.errorCode)
        // The service that stops only now writes nothing.
        StayConnectedPrefs(context).active = false
        for (prefs in listOf("biatec_vault_markers", "biatec_lock_markers", "stay_connected")) {
            assertTrue(prefs, context.getSharedPreferences(prefs, Context.MODE_PRIVATE).all.isEmpty())
        }
        assertFalse(wrappedFile.exists())
        assertFalse(File(wrappedFile.path + ".new").exists())
        assertEquals(emptyList<String>(), keystore().aliases().toList().filter { it.startsWith("biatec.lock") || it.startsWith("biatec.vault") })
        assertFalse(binding.armed)
        assertEquals(EnrolledSet.SAME, binding.check())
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
        assertEquals("not_opening", call("dropWeakKey", mapOf("sealedAgain" to true)).errorCode)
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
            assertEquals(how, "not_opening", call("secretLost").errorCode)
            assertEquals(how, "not_opening", call("dropWeakKey", mapOf("sealedAgain" to true)).errorCode)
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
