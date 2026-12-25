package io.biatec.authenticator

import android.content.pm.PackageManager
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.security.keystore.UserNotAuthenticatedException
import android.security.keystore.StrongBoxUnavailableException
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricManager.Authenticators.BIOMETRIC_STRONG
import androidx.biometric.BiometricPrompt
import androidx.fragment.app.FragmentActivity
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import android.os.Handler
import android.os.Looper
import java.security.InvalidAlgorithmParameterException
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Hardware-backed AES-256-GCM for the two-factor vault (channel io.biatec.authenticator/vault).
 *
 * Two non-exportable keys live in the Android Keystore, StrongBox when the device has it:
 *  - metadata: no user authentication, so the account list can be shown before the user proves anything;
 *  - secret: setUserAuthenticationRequired(true) with a strong biometric only (no screen-lock PIN), a 30 second window after each strong biometric (the app's own unlock counts), then a prompt, and invalidated when a fingerprint or face is added or removed.
 *    Android 9 and 10 cannot make such a key: there the same promise is kept by [VaultSession], a data key wrapped by a key that needs a biometric for every use.
 * seal returns nonce(12) || ciphertext || tag; the platform makes the nonce (randomized encryption is required of the key), and the
 * associated data is authenticated with updateAAD. Nothing here logs: not a key, a secret, an alias or an exception text.
 */
private const val VAULT_AUTH_SECONDS = 30

class VaultPlugin(private val context: android.content.Context) : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null
    private var activity: FragmentActivity? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(binding.binaryMessenger, "io.biatec.authenticator/vault").also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) { activity = binding.activity as? FragmentActivity }
    override fun onDetachedFromActivityForConfigChanges() { activity = null }
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) { activity = binding.activity as? FragmentActivity }
    override fun onDetachedFromActivity() { activity = null }

    // Key generation (StrongBox especially) and the AEAD work take a while: they run off the platform thread, and the answer is posted back to it.
    private var worker: ExecutorService = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    // A marker kept next to the app (never in a backup: allowBackup is off) that says the secret key was made here, so a key that is gone
    // is reported as invalidated instead of being quietly replaced, which would make the vault unreadable.
    private val markers by lazy { context.getSharedPreferences("biatec_vault_markers", android.content.Context.MODE_PRIVATE) }

    /** Answers the channel call once, whatever the prompt callbacks do afterwards. */
    private class Once(private val result: MethodChannel.Result, private val main: Handler) {
        private val done = AtomicBoolean(false)
        fun success(value: Any?) { if (done.compareAndSet(false, true)) main.post { result.success(value) } }
        /** Answers with an opened value and wipes it: the engine has its own copy when `success` returns. Also when nobody waits for it any more. */
        fun opened(value: ByteArray) {
            if (!done.compareAndSet(false, true)) return value.fill(0)
            main.post { try { result.success(value) } finally { value.fill(0) } }
        }
        fun error(code: String, message: String) { if (done.compareAndSet(false, true)) main.post { result.error(code, message, null) } }
    }

    private val session by lazy { VaultSession.of(context) }

    private fun alias(purpose: String) = if (purpose == "secret") SECRET_ALIAS else "biatec.vault.metadata"

    /** Answers with what [block] returns, off the platform thread. */
    private fun answer(result: MethodChannel.Result, block: () -> Any?) {
        if (worker.isShutdown) worker = Executors.newSingleThreadExecutor()
        val once = Once(result, main)
        worker.execute { guarded(once) { once.success(block()) } }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "deleteKeys" -> answer(result) {
                session.deleteKeys()
                PerUseKey.delete(alias("metadata"))
                markers.edit().clear().commit()
                null
            }
            // The app locked. (A keystore key with a time window cannot be closed early: it stays open for the rest of its 30 seconds, but the app asks again before it reads.)
            "endSession" -> { session.end(); result.success(null) }
            // Whether the secret key stopped working because the biometrics changed. Asks the user for nothing.
            // The old weak key does not notice the change by itself: it is given up with the set it was made for.
            "secretLost" -> answer(result) { session.isLost() || (session.justPassed() && session.isEnded()) || (session.hasWeakKey() && BiometricBinding(context).check() == EnrolledSet.CHANGED) }
            // The records are still sealed with a key the phone's PIN opens (made on Android 9 or 10): the vault seals them again ("reseal") and then drops that key.
            "hasWeakKey" -> answer(result) { session.hasWeakKey() }
            "dropWeakKey" -> answer(result) { session.dropWeakKey(call.argument<Boolean>("sealedAgain") != false); null }
            "seal", "open", "reseal" -> {
                val purpose = call.argument<String>("purpose")
                val data = call.argument<ByteArray>("data")
                val aad = call.argument<ByteArray>("aad")
                if ((purpose != "metadata" && purpose != "secret") || data == null || aad == null) {
                    return result.error("bad_args", "purpose, data and aad are required", null)
                }
                // The words of the prompt for the secret key, in the app's language; the system refuses an empty title or button.
                val title = call.argument<String>("title")
                val cancel = call.argument<String>("cancel")
                if (title.isNullOrBlank() || cancel.isNullOrBlank()) return result.error("bad_args", "title and cancel are required", null)
                val words = PromptWords(title, cancel, OpenPrompt.cancels)
                if (worker.isShutdown) worker = Executors.newSingleThreadExecutor()
                val once = Once(result, main)
                worker.execute { if (call.method == "reseal") reseal(data, aad, words, once) else run(call.method == "seal", purpose, data, aad, words, once) }
            }
            else -> result.notImplemented()
        }
    }

    private fun newCipher(seal: Boolean, purpose: String, data: ByteArray): Cipher {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        if (seal) {
            cipher.init(Cipher.ENCRYPT_MODE, key(purpose))
        } else {
            cipher.init(Cipher.DECRYPT_MODE, key(purpose), GCMParameterSpec(128, data.copyOfRange(0, 12)))
        }
        return cipher
    }

    /** Runs [block], turning the failures the keystore can cause into the codes Dart expects. */
    private fun guarded(result: Once, block: () -> Unit) {
        try {
            block()
        } catch (e: KeyPermanentlyInvalidatedException) {
            result.error("biometrics_changed", "The vault key was invalidated")
        } catch (e: java.security.InvalidKeyException) {
            // The key is there and the keystore refuses it now: the phone counts as locked for it (Android 12 and later), or the biometric just given does not open it.
            result.error("not_opening", "The keystore does not open the key now")
        } catch (e: NotOpeningException) {
            result.error("not_opening", "The keystore does not open the key now")
        } catch (e: KeystoreUnavailable) {
            result.error("not_opening", "The keystore gave no answer")
        } catch (e: NoBiometricsException) {
            result.error("auth_failed", "No strong biometric is enrolled")
        } catch (e: Throwable) {
            result.error("keystore_error", "The keystore could not do that")
        }
    }

    private fun run(seal: Boolean, purpose: String, data: ByteArray, aad: ByteArray, words: PromptWords, result: Once) {
        guarded(result) {
            if (!seal && data.size < 12 + 16) return@guarded result.error("bad_data", "too short")
            if (purpose != "secret") return@guarded finish(newCipher(seal, purpose, data), seal, data, aad, result)
            if (session.applies() && (seal || isResealed(data))) return@guarded withDataKey(words, result) { key -> finish(dataCipher(seal, key, data), seal, data, aad, result, VaultSession.MAGIC) }
            withWindow(words, result) {
                finish(newCipher(seal, purpose, data), seal, data, aad, result)
            }
        }
    }

    private fun isResealed(data: ByteArray) = data.size >= VaultSession.MAGIC.size + 12 + 16 && data.copyOfRange(0, VaultSession.MAGIC.size).contentEquals(VaultSession.MAGIC)

    private fun dataCipher(seal: Boolean, key: SecretKey, data: ByteArray): Cipher = PerUseKey.newCipher().apply {
        val at = VaultSession.MAGIC.size
        if (seal) init(Cipher.ENCRYPT_MODE, key) else init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, data.copyOfRange(at, at + 12)))
    }

    /** Runs [then] with the data key: at once while its window is open, else after one strong biometric, whose CryptoObject is what unwraps it. */
    private fun withDataKey(words: PromptWords, result: Once, then: (SecretKey) -> Unit) {
        session.key()?.let { return then(it) }
        val opening = try {
            session.opening(words.asked)
        } catch (e: IllegalStateException) {
            throw NoBiometricsException()
        } catch (e: InvalidAlgorithmParameterException) {
            throw NoBiometricsException()
        }
        prompt(words, result, BiometricPrompt.CryptoObject(opening.cipher)) {
            session.opened(opening)
            then(session.key() ?: throw IllegalStateException("The window is closed"))
        }
    }

    /** A record of the old key of Android 9 and 10 sealed with the data key. One that already is comes back as it was, so an upgrade that was cut off can start again. */
    private fun reseal(data: ByteArray, aad: ByteArray, words: PromptWords, result: Once) {
        guarded(result) {
            if (isResealed(data)) return@guarded result.success(data)
            if (data.size < 12 + 16) return@guarded result.error("bad_data", "too short")
            if (!session.hasWeakKey()) throw KeyPermanentlyInvalidatedException("The key is gone")
            withDataKey(words, result) {
                withWindow(words, result) {
                    val old = newCipher(false, "secret", data)
                    old.updateAAD(aad)
                    val plain = try {
                        old.doFinal(data, 12, data.size - 12)
                    } catch (e: javax.crypto.AEADBadTagException) {
                        return@withWindow result.error("bad_data", "A sealed value did not verify")
                    }
                    try {
                        // Asked again: the prompt for the old key may have taken longer than the window of the new one.
                        withDataKey(words, result) { key ->
                            // The old record is about to be replaced: a key that is only in memory would take every code with it.
                            if (!session.isStored()) throw KeystoreUnavailable()
                            finish(dataCipher(true, key, plain), true, plain, aad, result, VaultSession.MAGIC, wipe = true)
                        }
                    } catch (e: Throwable) {
                        plain.fill(0)
                        throw e
                    }
                }
            }
        }
    }

    /** Runs [then], which uses the keystore's own secret key. */
    private fun withWindow(words: PromptWords, result: Once, then: () -> Unit) {
        // The secret key accepts a strong biometric for a short window (see generate): the unlock that opened the app counts, so the codes
        // of every account open without a prompt each. When the window has run out the user is asked once more, then the key is used.
        try {
            then()
        } catch (e: UserNotAuthenticatedException) {
            // Another prompt right after one would not help. Unless the key is certainly ended, the user is told what may help.
            if (session.justPassed()) throw if (session.isEnded()) KeyPermanentlyInvalidatedException("The key was ended") else NotOpeningException()
            prompt(words, result, null) { then() }
        }
    }

    private class PromptWords(val title: String, val cancel: String, val asked: Int)

    private class NoBiometricsException : Exception()

    private class NotOpeningException : Exception()

    /** [head] is what stands in front of the nonce of a record: nothing for the keystore's own key. */
    private fun finish(cipher: Cipher, seal: Boolean, data: ByteArray, aad: ByteArray, result: Once, head: ByteArray = ByteArray(0), wipe: Boolean = false) {
        try {
            cipher.updateAAD(aad)
            if (seal) {
                result.success(head + cipher.iv + cipher.doFinal(data))
            } else {
                val from = head.size + 12
                result.opened(cipher.doFinal(data, from, data.size - from))
            }
        } catch (e: javax.crypto.AEADBadTagException) {
            result.error("bad_data", "A sealed value did not verify")
        } catch (e: Throwable) {
            result.error("keystore_error", "The keystore could not do that")
        } finally {
            if (wipe) data.fill(0)
        }
    }

    /** The strong-biometric prompt that opens the secret key: its time window, or the operation of [crypto]. [then] runs off the platform thread. */
    private fun prompt(words: PromptWords, result: Once, crypto: BiometricPrompt.CryptoObject?, then: () -> Unit) {
        val host = activity ?: return result.error("auth_failed", "No screen to ask on")
        if (BiometricManager.from(context).canAuthenticate(BIOMETRIC_STRONG) != BiometricManager.BIOMETRIC_SUCCESS) {
            return result.error("auth_failed", "No strong biometric is available")
        }
        val info = BiometricPrompt.PromptInfo.Builder()
            .setTitle(words.title)
            .setNegativeButtonText(words.cancel)
            .setAllowedAuthenticators(BIOMETRIC_STRONG)
            .setConfirmationRequired(false)
            .build()
        val callback = object : BiometricPrompt.AuthenticationCallback() {
            override fun onAuthenticationSucceeded(r: BiometricPrompt.AuthenticationResult) {
                session.passed()
                worker.execute { guarded(result, then) }
            }

            override fun onAuthenticationError(code: Int, message: CharSequence) {
                result.error("auth_failed", "The biometric check did not succeed")
            }
        }
        host.runOnUiThread {
            try {
                OpenPrompt.show(host, info, crypto, words.asked, callback) { result.error("auth_failed", "The app locked, or another prompt is open") }
            } catch (e: Throwable) {
                result.error("auth_failed", "The biometric check could not start")
            }
        }
    }

    private fun key(purpose: String): SecretKey {
        val existing = PerUseKey.find(alias(purpose)) as? SecretKey
        if (existing != null) return existing
        if (markers.getBoolean(purpose, false)) throw KeyPermanentlyInvalidatedException("The key is gone")
        if (purpose == "secret") session.beforeMaking()
        val hasStrongBox = context.packageManager.hasSystemFeature(PackageManager.FEATURE_STRONGBOX_KEYSTORE)
        val created = try {
            generate(purpose, hasStrongBox)
        } catch (e: StrongBoxUnavailableException) {
            generate(purpose, false)
        } catch (e: IllegalStateException) {
            // The secret key needs an enrolled biometric.
            if (purpose == "secret") throw NoBiometricsException() else throw e
        } catch (e: InvalidAlgorithmParameterException) {
            if (purpose == "secret") throw NoBiometricsException() else throw e
        }
        markers.edit().putBoolean(purpose, true).apply()
        return created
    }

    private fun generate(purpose: String, strongBox: Boolean): SecretKey = generate(alias(purpose), purpose == "secret", strongBox)

    companion object {
        /** The alias of the key that opens the secrets. */
        const val SECRET_ALIAS = "biatec.vault.secret"

        /** Makes the key of the vault under [alias]: the one that needs the user when [secret]. */
        fun generate(alias: String, secret: Boolean, strongBox: Boolean): SecretKey {
            val builder = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .setRandomizedEncryptionRequired(true)
            if (strongBox) builder.setIsStrongBoxBacked(true)
            if (secret) {
                builder.setUserAuthenticationRequired(true)
                builder.setInvalidatedByBiometricEnrollment(true)
                // Below Android 11 there is no such key that the PIN does not open as well: VaultSession is used there, and this is never reached.
                check(Build.VERSION.SDK_INT >= Build.VERSION_CODES.R)
                // A strong biometric opens the key for VAULT_AUTH_SECONDS, so the list of codes opens with the unlock instead of one prompt per account.
                builder.setUserAuthenticationParameters(VAULT_AUTH_SECONDS, KeyProperties.AUTH_BIOMETRIC_STRONG)
                builder.setUnlockedDeviceRequired(true)
            }
            val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
            gen.init(builder.build())
            return gen.generateKey()
        }
    }
}
