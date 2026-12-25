package io.biatec.authenticator

import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyInfo
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.security.keystore.StrongBoxUnavailableException
import android.security.keystore.UserNotAuthenticatedException
import android.util.Base64
import androidx.biometric.BiometricManager.Authenticators.BIOMETRIC_STRONG
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricPrompt
import androidx.fragment.app.FragmentActivity
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.security.InvalidAlgorithmParameterException
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.ProviderException
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Android Keystore implementation of the device key channel (io.biatec.authenticator/keystore): TWO keys (protocol 1.1).
 *
 *  - Approval key: setUserAuthenticationRequired(true) with setUserAuthenticationParameters(0, AUTH_BIOMETRIC_STRONG), so the keystore itself
 *    wants a strong biometric for EVERY signature (no time window, no device PIN), invalidated when a fingerprint or face is enrolled, usable
 *    only while the device is unlocked, StrongBox when the device has it. Signing is one operation with the prompt: a BiometricPrompt whose
 *    CryptoObject wraps the Signature, so nothing in this app (or code running as it) can sign with this key without the prompt.
 *  - Presence key: usable while the device is unlocked, no user authentication. Signs device proofs, deny and code_failed receipts.
 *
 * Both are non-exportable: only sign is offered. After the approval key is made, KeyInfo is read back and the key is refused (and both keys
 * deleted) unless it is in hardware, authentication bound and invalidated by biometric enrollment. Nothing here logs a key, an alias or an
 * exception text. There is no fallback to a software key or to the device credential.
 */
class KeystorePlugin(private val context: android.content.Context) : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null
    private var activity: FragmentActivity? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(binding.binaryMessenger, "io.biatec.authenticator/keystore").also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        worker.shutdown()
    }

    // The activity is only there in the app (not in the foreground service's engine): the approval prompt needs it, the presence key does not.
    override fun onAttachedToActivity(binding: ActivityPluginBinding) { activity = binding.activity as? FragmentActivity }
    override fun onDetachedFromActivityForConfigChanges() { activity = null }
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) { activity = binding.activity as? FragmentActivity }
    override fun onDetachedFromActivity() { activity = null }

    private val ks: KeyStore get() = PerUseKey.store

    // Keystore work (key generation, signing) can take hundreds of milliseconds, StrongBox more: it runs off the platform thread and the
    // result is posted back to it, as MethodChannel requires.
    private var worker: ExecutorService = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    // Kept next to the app (never in a backup: allowBackup is off): says the approval key was made here, so a key that is gone (the system
    // removes it when the last biometric is removed) is reported as invalidated instead of as a fresh install.
    private val markers by lazy { context.getSharedPreferences("biatec_device_key_markers", android.content.Context.MODE_PRIVATE) }

    private companion object {
        const val APPROVAL_ALIAS = "biatec.device.approval.v2"
        const val PRESENCE_ALIAS = "biatec.device.presence.v2"
        const val MARKER = "approval_created"
    }

    /** A failure with a code Dart can tell apart from an unexpected keystore error. */
    private class PluginError(val code: String, message: String, val details: Any? = null) : Exception(message)

    /** Answers the channel call once, whatever the prompt callbacks do afterwards. */
    private class Once(private val result: MethodChannel.Result, private val main: Handler, private val onDone: (() -> Unit)? = null) {
        private val done = AtomicBoolean(false)
        fun success(value: Any?) { if (done.compareAndSet(false, true)) { onDone?.invoke(); main.post { result.success(value) } } }
        fun error(code: String, message: String, details: Any? = null) { if (done.compareAndSet(false, true)) { onDone?.invoke(); main.post { result.error(code, message, details) } } }
    }

    // One approval prompt at a time: a second signApproval while one is open fails at once (prompt_active) instead of stacking a second prompt.
    private val promptActive = AtomicBoolean(false)

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val method = call.method
        val asked = OpenPrompt.cancels
        val data = call.argument<ByteArray>("data")
        val flight = method == "signApproval"
        if (flight && !promptActive.compareAndSet(false, true)) {
            Once(result, main).error("prompt_active", "Another approval prompt is already open")
            return
        }
        val once = Once(result, main, if (flight) ({ promptActive.set(false) }) else null)
        // Created again after a detach (the plugin instance can be attached to another engine).
        if (worker.isShutdown) worker = Executors.newSingleThreadExecutor()
        try {
        worker.execute {
            try {
                when (method) {
                    "generateKeys" -> once.success(generateKeys())
                    "load" -> once.success(when (call.argument<String>("use")) {
                        "approval" -> publicOf(APPROVAL_ALIAS, true)
                        "presence" -> publicOf(PRESENCE_ALIAS, false)
                        else -> throw PluginError("bad_args", "use is required")
                    })
                    "keysState" -> once.success(keysState())
                    "signPresence" -> once.success(signWith(PRESENCE_ALIAS, data))
                    // Single-key mode: only the prompt-free key is made (no approval key, no biometric needed), as before T-241.
                    "generatePresence" -> once.success(generatePresence())
                    // The key of an install from before the two keys, under its old random alias: still found and signed with in single-key mode.
                    "loadLegacy" -> once.success(publicOf(legacyAlias(call), false))
                    "signLegacy" -> once.success(signWith(legacyAlias(call), data))
                    "signApproval" -> signApproval(asked, data, call.argument<String>("title"), call.argument<String>("subtitle"), call.argument<String>("cancel"), once)
                    "deleteKeys" -> { deleteKeys(); once.success(null) }
                    // The single key of an install from before the two keys, by its alias.
                    "delete" -> {
                        val alias = call.argument<String>("alias")
                        if (alias.isNullOrEmpty()) throw PluginError("bad_args", "alias is required")
                        if (alias != APPROVAL_ALIAS && alias != PRESENCE_ALIAS && ks.containsAlias(alias)) ks.deleteEntry(alias)
                        once.success(null)
                    }
                    else -> main.post { result.notImplemented() }
                }
            } catch (e: PluginError) {
                once.error(e.code, e.message ?: "", e.details)
            } catch (e: java.security.InvalidKeyException) {
                if (e is KeyPermanentlyInvalidatedException) once.error("keystore_error", "The keystore could not do that")
                else once.error("phone_locked", "The keystore treats the phone as locked")
            } catch (e: Throwable) {
                // Throwable, not Exception: a class that is missing on an old API level must still answer Dart instead of leaving the call open.
                once.error("keystore_error", "The keystore could not do that")
            }
        }
        } catch (e: Throwable) {
            // The worker refused the job: answer, and (through Once) release the single prompt flag.
            once.error("keystore_error", "The keystore could not do that")
        }
    }

    // --- Presence key -------------------------------------------------------------------------------------------------------------------

    private fun legacyAlias(call: MethodCall): String {
        val alias = call.argument<String>("alias")
        if (alias.isNullOrEmpty() || alias == APPROVAL_ALIAS || alias == PRESENCE_ALIAS) throw PluginError("bad_args", "alias is required")
        return alias
    }

    private fun generatePresence(): Map<String, Any> {
        publicOf(PRESENCE_ALIAS, false)?.let { return it }
        // unlocked = false: single-key mode keeps the key usable while the phone is locked (no setUnlockedDeviceRequired).
        make(PRESENCE_ALIAS, false, unlocked = false)
        val presence = publicOf(PRESENCE_ALIAS, false)!!
        if (presence["securityLevel"] == "software") {
            if (ks.containsAlias(PRESENCE_ALIAS)) ks.deleteEntry(PRESENCE_ALIAS)
            throw PluginError("insecure_key", "The keystore holds the key in software", mapOf("securityLevel" to "software"))
        }
        return presence
    }

    private fun signWith(alias: String, data: ByteArray?): ByteArray {
        if (data == null) throw PluginError("bad_args", "data is required")
        val key = ks.getKey(alias, null) as? PrivateKey ?: throw PluginError("no_key", "No such key")
        val der = Signature.getInstance("SHA256withECDSA").run { initSign(key); update(data); sign() }
        return derToRaw(der)
    }

    // --- Approval key -------------------------------------------------------------------------------------------------------------------

    /**
     * The prompt and the signature are one operation: the CryptoObject wraps a Signature that was initialised with the approval key, and the
     * keystore releases the key for this one operation only after BiometricPrompt reports a strong biometric. Strong biometrics only: no
     * setNegativeButtonText-less device-credential mode, so the PIN can never stand in for the fingerprint or face.
     */
    private fun signApproval(asked: Int, data: ByteArray?, title: String?, subtitle: String?, cancel: String?, result: Once) {
        // The words of the prompt come from Dart, in the app's language; the system refuses an empty title or button.
        if (data == null || title.isNullOrBlank() || cancel.isNullOrBlank()) return result.error("bad_args", "data, title and cancel are required")
        val host = activity ?: return result.error("no_activity", "No screen to ask on")
        // A keystore that does not answer is not a key that is gone.
        val key = try {
            PerUseKey.find(APPROVAL_ALIAS) as? PrivateKey
        } catch (e: KeyPermanentlyInvalidatedException) {
            null
        }
        if (key == null) {
            return if (markers.getBoolean(MARKER, false)) result.error("approval_key_invalidated", "The approval key is gone")
            else result.error("no_key", "No approval key")
        }
        val signature = Signature.getInstance("SHA256withECDSA")
        try {
            signature.initSign(key)
        } catch (e: KeyPermanentlyInvalidatedException) {
            stateCache = Pair("approval_key_invalidated", SystemClock.elapsedRealtime())
            return result.error("approval_key_invalidated", "The approval key was invalidated")
        } catch (e: java.security.InvalidKeyException) {
            // The key needs an unlocked phone, and one that was unlocked with a weaker biometric does not count (Android 12 and later).
            return result.error("phone_locked", "The keystore treats the phone as locked")
        }
        val info = BiometricPrompt.PromptInfo.Builder()
            .setTitle(title.take(80))
            .setSubtitle(subtitle?.take(160))
            .setNegativeButtonText(cancel)
            .setAllowedAuthenticators(BIOMETRIC_STRONG)
            // A face is not accepted by merely looking at the phone: the user taps Confirm.
            .setConfirmationRequired(true)
            .build()
        val callback = object : BiometricPrompt.AuthenticationCallback() {
            override fun onAuthenticationSucceeded(r: BiometricPrompt.AuthenticationResult) {
                // Signing is the keystore's work again: off the platform thread. The worker is made again if the plugin was detached meanwhile, and
                // whatever happens the Dart call is answered.
                try {
                    if (worker.isShutdown) worker = Executors.newSingleThreadExecutor()
                    worker.execute {
                    try {
                        val s = r.cryptoObject?.signature ?: return@execute result.error("auth_failed", "The biometric check gave no signature")
                        s.update(data)
                        result.success(derToRaw(s.sign()))
                    } catch (e: KeyPermanentlyInvalidatedException) {
                        result.error("approval_key_invalidated", "The approval key was invalidated")
                    } catch (e: Throwable) {
                        result.error("auth_failed", "The signature could not be made")
                    }
                    }
                } catch (e: Throwable) {
                    result.error("auth_failed", "The signature could not be made")
                }
            }

            override fun onAuthenticationError(code: Int, message: CharSequence) {
                when (code) {
                    BiometricPrompt.ERROR_USER_CANCELED, BiometricPrompt.ERROR_NEGATIVE_BUTTON, BiometricPrompt.ERROR_CANCELED ->
                        result.error("cancelled", "The biometric check was cancelled")
                    BiometricPrompt.ERROR_LOCKOUT, BiometricPrompt.ERROR_LOCKOUT_PERMANENT ->
                        result.error("locked_out", "Too many tries. Wait a moment or unlock the phone with its PIN, then try again.")
                    BiometricPrompt.ERROR_NO_BIOMETRICS, BiometricPrompt.ERROR_HW_NOT_PRESENT, BiometricPrompt.ERROR_HW_UNAVAILABLE ->
                        result.error("no_biometrics", "No strong biometric is available on this phone")
                    else -> result.error("auth_failed", "The biometric check did not succeed")
                }
            }
            // onAuthenticationFailed (a finger that did not match): the prompt stays open and the user tries again.
        }
        host.runOnUiThread {
            try {
                OpenPrompt.show(host, info, BiometricPrompt.CryptoObject(signature), asked, callback) { busy ->
                    if (busy) result.error("prompt_active", "Another prompt is already open") else result.error("cancelled", "The app locked")
                }
            } catch (e: Throwable) {
                result.error("auth_failed", "The biometric check could not start")
            }
        }
    }

    // --- Creating and reading the keys --------------------------------------------------------------------------------------------------

    private fun hasStrongBox() = context.packageManager.hasSystemFeature(PackageManager.FEATURE_STRONGBOX_KEYSTORE)

    private fun spec(alias: String, approval: Boolean, strongBox: Boolean, unlocked: Boolean): KeyGenParameterSpec {
        val b = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
            .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
            .setDigests(KeyProperties.DIGEST_SHA256)
        if (strongBox) b.setIsStrongBoxBacked(true)
        // Two-key keys need an unlocked phone (the spec). The single-key-mode key does NOT: it is usable while locked, as before T-241, so the stay-connected service keeps working.
        if (unlocked && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) b.setUnlockedDeviceRequired(true)
        if (approval) {
            b.setUserAuthenticationRequired(true)
            // Per use (timeout 0), strong biometric only: no device credential.
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                b.setUserAuthenticationParameters(0, KeyProperties.AUTH_BIOMETRIC_STRONG)
            } else {
                @Suppress("DEPRECATION")
                b.setUserAuthenticationValidityDurationSeconds(-1) // -1: every use needs a fingerprint (API 23 to 29)
            }
            b.setInvalidatedByBiometricEnrollment(true)
        }
        return b.build()
    }

    private fun make(alias: String, approval: Boolean, unlocked: Boolean = true) {
        val gen = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore")
        val strongBox = hasStrongBox()
        try {
            gen.initialize(spec(alias, approval, strongBox, unlocked))
            gen.generateKeyPair()
        } catch (e: Exception) {
            // Devices that advertise StrongBox can still refuse the key: fall back to the TEE, but only for the failures StrongBox is known to
            // cause. Anything else, or no StrongBox at all, is a real error.
            if (strongBox && (e is StrongBoxUnavailableException || e is ProviderException || e is InvalidAlgorithmParameterException)) {
                try {
                    gen.initialize(spec(alias, approval, false, unlocked))
                    gen.generateKeyPair()
                    return
                } catch (e2: Exception) {
                    throw mapCreateError(e2, approval)
                }
            }
            throw mapCreateError(e, approval)
        }
    }

    /** A key with user authentication needs an enrolled biometric: the keystore refuses without one. */
    private fun mapCreateError(e: Exception, approval: Boolean): Exception {
        if (approval && (e is IllegalStateException || e is InvalidAlgorithmParameterException || e is ProviderException)) {
            // Only a phone that really has no strong biometric enrolled is told to set one up; any other refusal is a key generation failure.
            val none = BiometricManager.from(context).canAuthenticate(BIOMETRIC_STRONG) == BiometricManager.BIOMETRIC_ERROR_NONE_ENROLLED
            return if (none) PluginError("no_biometrics", "A strong biometric (fingerprint or face) must be set up on this phone first")
            else PluginError("key_generation_failed", "The keystore could not create the key")
        }
        return e
    }

    private fun generateKeys(): Map<String, Any> {
        // Reuse needs a fresh probe, not the cached state.
        stateCache = null
        val existingApproval = publicOf(APPROVAL_ALIAS, true)
        val existingPresence = publicOf(PRESENCE_ALIAS, false)
        // KeyInfo still says authBound for a key that a biometric change invalidated: reuse the keys only when the approval key can start a signature.
        if (existingApproval != null && existingPresence != null && existingApproval["authBound"] == true && keysState() == "ok") {
            return mapOf("approval" to existingApproval, "presence" to existingPresence)
        }
        // Both or neither: a half set (an interrupted enrollment, an invalidated key) is removed and made again.
        deleteKeys()
        make(APPROVAL_ALIAS, true)
        markers.edit().putBoolean(MARKER, true).apply()
        val approval = publicOf(APPROVAL_ALIAS, true)!!
        // Read back, never assumed: refuse unless the keystore says the key is in hardware, needs authentication for every use and is
        // invalidated by a biometric enrollment. Nothing is enrolled with such a key.
        if (approval["securityLevel"] == "software" || approval["securityLevel"] == "unknown" || approval["authBound"] != true) {
            deleteKeys()
            throw PluginError("insecure_key", "This phone cannot protect approvals", mapOf("securityLevel" to approval["securityLevel"]))
        }
        make(PRESENCE_ALIAS, false)
        val presence = publicOf(PRESENCE_ALIAS, false)!!
        if (presence["securityLevel"] == "software") {
            deleteKeys()
            throw PluginError("insecure_key", "The keystore holds the presence key in software", mapOf("securityLevel" to "software"))
        }
        return mapOf("approval" to approval, "presence" to presence)
    }

    private fun deleteKeys() {
        stateCache = null
        if (ks.containsAlias(APPROVAL_ALIAS)) ks.deleteEntry(APPROVAL_ALIAS)
        if (ks.containsAlias(PRESENCE_ALIAS)) ks.deleteEntry(PRESENCE_ALIAS)
        markers.edit().clear().apply()
    }

    /** Without a prompt: both keys there and the approval key still usable (initSign throws when the biometrics changed), invalidated, or missing. */
    // keysState is read from a cache. An initSign probe leaves a keymaster operation open until it is garbage collected (the keystore has a small
    // number of them), so the probe runs at most once per STATE_TTL_MS, and never on a call that follows a signApproval outcome: signApproval's own initSign
    // (the only long-lived operation) updates the cache (an invalidated key is seen there before any prompt). Dart reads the state once when the approval
    // card loads. deleteKeys and generateKeys clear it.
    @Volatile private var stateCache: Pair<String, Long>? = null
    private val STATE_TTL_MS = 5 * 60 * 1000L

    private fun keysState(): String {
        val cached = stateCache
        if (cached != null && SystemClock.elapsedRealtime() - cached.second < STATE_TTL_MS) return cached.first
        val state = probeKeysState()
        stateCache = Pair(state, SystemClock.elapsedRealtime())
        return state
    }

    private fun probeKeysState(): String {
        val gone = if (markers.getBoolean(MARKER, false)) "approval_key_invalidated" else "missing"
        // "ok" only when the approval key was really loaded and a signature can be started with it.
        val key = try {
            PerUseKey.find(APPROVAL_ALIAS) as? PrivateKey
        } catch (e: KeyPermanentlyInvalidatedException) {
            return "approval_key_invalidated"
        } ?: return gone
        if (PerUseKey.find(PRESENCE_ALIAS) == null) return "missing"
        return try {
            // For a per-use key this only starts the operation: it throws when the key was invalidated and asks for nothing.
            Signature.getInstance("SHA256withECDSA").initSign(key)
            "ok"
        } catch (e: KeyPermanentlyInvalidatedException) {
            "approval_key_invalidated"
        } catch (e: UserNotAuthenticatedException) {
            "ok" // There and not ended: the phone counts as locked for it. The signature says so.
        }
        // Anything else (the keystore is busy) is thrown: Dart then keeps the state it had, and never reads it as ok.
    }

    private fun publicOf(alias: String, approval: Boolean): Map<String, Any>? {
        val cert = ks.getCertificate(alias)
        if (cert == null) {
            // Also the answer of a keystore that could not be reached. Without a clear "no such key" the keys would be made again over good ones.
            val there = try { PerUseKey.find(alias) != null } catch (e: KeyPermanentlyInvalidatedException) { false }
            if (there) throw KeystoreUnavailable()
            return null
        }
        val pub = cert.publicKey as ECPublicKey
        val info = keyInfo(alias)
        return mapOf(
            "x" to b64(fixed(pub.w.affineX)),
            "y" to b64(fixed(pub.w.affineY)),
            "securityLevel" to securityLevel(info),
            "authBound" to (approval && isAuthBound(info)),
        )
    }

    /** KeyInfo of the key, or null when it cannot be read (an invalidated key can refuse). */
    private fun keyInfo(alias: String): KeyInfo? = try {
        val key = ks.getKey(alias, null) as PrivateKey
        KeyFactory.getInstance(key.algorithm, "AndroidKeyStore").getKeySpec(key, KeyInfo::class.java)
    } catch (e: Exception) {
        // Nothing is logged: not even an exception, whose text can name keys.
        null
    }

    /** KeyInfo says: authentication for every use, strong biometric only (API 30+), invalidated by biometric enrollment, in hardware. */
    private fun isAuthBound(info: KeyInfo?): Boolean {
        if (info == null || !info.isUserAuthenticationRequired || !info.isInvalidatedByBiometricEnrollment) return false
        if (info.userAuthenticationValidityDurationSeconds > 0) return false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            if (info.userAuthenticationType and KeyProperties.AUTH_BIOMETRIC_STRONG == 0) return false
            if (info.userAuthenticationType and KeyProperties.AUTH_DEVICE_CREDENTIAL != 0) return false
        }
        return securityLevel(info).let { it != "software" && it != "unknown" }
    }

    /**
     * Where the key lives, from KeyInfo: strongbox, tee, hardware (below API 31 the platform only says "inside secure hardware"),
     * software, or unknown when it cannot be read. The Dart side treats software and unknown as not good enough.
     */
    private fun securityLevel(info: KeyInfo?): String {
        if (info == null) return "unknown"
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            when (info.securityLevel) {
                KeyProperties.SECURITY_LEVEL_STRONGBOX -> "strongbox"
                KeyProperties.SECURITY_LEVEL_TRUSTED_ENVIRONMENT -> "tee"
                KeyProperties.SECURITY_LEVEL_UNKNOWN_SECURE -> "hardware"
                KeyProperties.SECURITY_LEVEL_SOFTWARE -> "software"
                else -> "unknown"
            }
        } else {
            @Suppress("DEPRECATION")
            if (info.isInsideSecureHardware) "hardware" else "software"
        }
    }

    private fun fixed(n: java.math.BigInteger): ByteArray {
        val raw = n.toByteArray().dropWhile { it.toInt() == 0 }.toByteArray()
        return ByteArray(32 - raw.size) + raw
    }

    private fun b64(b: ByteArray) = Base64.encodeToString(b, Base64.URL_SAFE or Base64.NO_PADDING or Base64.NO_WRAP)

    /** Converts an ASN.1 DER ECDSA signature to the raw r||s form JWS ES256 uses. */
    private fun derToRaw(der: ByteArray): ByteArray {
        var i = 2
        if (der[1].toInt() and 0x80 != 0) i += (der[1].toInt() and 0x7f)
        fun int(): ByteArray {
            val len = der[i + 1].toInt() and 0xff
            val v = der.copyOfRange(i + 2, i + 2 + len)
            i += 2 + len
            val trimmed = v.dropWhile { it.toInt() == 0 }.toByteArray()
            return ByteArray(32 - trimmed.size) + trimmed
        }
        val r = int()
        val s = int()
        return r + s
    }
}
