package io.biatec.authenticator

import android.app.KeyguardManager
import android.content.Context
import android.os.Build
import android.os.SystemClock
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyInfo
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.security.keystore.UserNotAuthenticatedException
import android.util.Base64
import androidx.biometric.BiometricPrompt
import androidx.fragment.app.FragmentActivity
import java.security.Key
import java.security.KeyStore
import java.security.PrivateKey
import java.security.SecureRandom
import java.security.Signature
import java.security.UnrecoverableKeyException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.SecretKeyFactory
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

// What ties the app to the fingerprints and faces enrolled on this phone. Nothing here logs: not a key, an alias or an exception text.

/** The biometric prompt this app has open, so that a lock closes it: a prompt never stays above the lock screen. */
internal object OpenPrompt {
    private var current: BiometricPrompt? = null
    private var closed: (() -> Unit)? = null

    /** How often [cancel] was called. Read it when a request for a prompt comes in, and give it to [show]. */
    @Volatile var cancels = 0
        private set

    /**
     * Starts [prompt] on the main thread. False when it is not shown: the app locked since the request came in, or it went to the background, where BiometricPrompt drops
     * the request without a word. [closed] answers the request when [cancel] closes the prompt, because the prompt itself is silent in some states (an activity that was stopped or
     * replaced); a request that is never answered would refuse every later one.
     */
    fun show(host: FragmentActivity, prompt: BiometricPrompt, info: BiometricPrompt.PromptInfo, crypto: BiometricPrompt.CryptoObject?, asked: Int, closed: () -> Unit): Boolean {
        if (asked != cancels || host.isDestroyed || host.supportFragmentManager.isStateSaved) return false
        current = prompt
        this.closed = closed
        if (crypto == null) prompt.authenticate(info) else prompt.authenticate(info, crypto)
        return true
    }

    /** From the main thread, first thing when a biometric succeeded: a lock from now on does not take back what the user just confirmed (a decision being signed). */
    fun passed() {
        current = null
        closed = null
    }

    /** From the main thread. Nothing happens when no prompt is open. */
    fun cancel() {
        cancels++
        val open = current
        val tell = closed
        passed()
        open?.cancelAuthentication()
        tell?.invoke()
    }
}

/** Keys that need a strong biometric for EVERY use and die when the enrolled set changes, on every Android version. */
internal object PerUseKey {
    val store: KeyStore by lazy { KeyStore.getInstance("AndroidKeyStore").apply { load(null) } }

    fun newCipher(): Cipher = Cipher.getInstance("AES/GCM/NoPadding")

    /** Makes the AES key [alias] and reads back what the keystore made of it: a key that is not bound to the biometrics is deleted, never used. */
    fun make(alias: String): SecretKey {
        val spec = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setRandomizedEncryptionRequired(true)
            .setUserAuthenticationRequired(true)
            .setInvalidatedByBiometricEnrollment(true)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            spec.setUserAuthenticationParameters(0, KeyProperties.AUTH_BIOMETRIC_STRONG)
        } else {
            // Below Android 11 a key with a time window also opens with the phone's PIN and survives a new fingerprint. Only -1, a biometric for every use, is bound to them.
            @Suppress("DEPRECATION")
            spec.setUserAuthenticationValidityDurationSeconds(-1)
        }
        val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        gen.init(spec.build())
        val key = gen.generateKey()
        if (!isBound(key)) {
            store.deleteEntry(alias)
            throw IllegalStateException("The key is not bound to the biometrics")
        }
        return key
    }

    private fun info(key: SecretKey) = SecretKeyFactory.getInstance(key.algorithm, "AndroidKeyStore").getKeySpec(key, KeyInfo::class.java) as KeyInfo

    private fun isBound(key: SecretKey): Boolean = info(key).let {
        it.isUserAuthenticationRequired && it.isInvalidatedByBiometricEnrollment && it.userAuthenticationValidityDurationSeconds <= 0
    }

    /** True for a key the phone's PIN opens too, or that a new fingerprint does not end. */
    fun isWeak(key: SecretKey): Boolean = !info(key).isInvalidatedByBiometricEnrollment

    /**
     * Whether the key [alias] stopped working because the biometrics changed: it says so when it is used, or it is gone although it was [made] here.
     * Asks the user for nothing. Any other failure (a busy keystore, a locked phone) is not a change.
     */
    fun isDead(alias: String, made: Boolean): Boolean {
        if (!store.containsAlias(alias)) return made
        val key: Key = try {
            store.getKey(alias, null)
        } catch (e: KeyPermanentlyInvalidatedException) {
            return true
        } catch (e: UnrecoverableKeyException) {
            return true
        } ?: return made
        return try {
            if (key is PrivateKey) {
                val s = Signature.getInstance("SHA256withECDSA")
                s.initSign(key)
                // Ends the operation just started: the keystore holds only a few at a time.
                try { s.sign() } catch (e: Exception) { /* not authenticated, as expected */ }
            } else {
                val c = newCipher()
                c.init(Cipher.ENCRYPT_MODE, key)
                try { c.doFinal() } catch (e: Exception) { /* not authenticated, as expected */ }
            }
            false
        } catch (e: KeyPermanentlyInvalidatedException) {
            true
        } catch (e: Exception) {
            false
        }
    }
}

/**
 * The secret key of the vault where one keystore key cannot do the job.
 *
 * From Android 11 a keystore key can be opened by a strong biometric for 30 seconds and still be bound to the enrolled set; the vault uses such a key (VaultPlugin).
 * On Android 9 and 10 a key with a time window also opens with the phone's PIN and survives a new fingerprint, and a key without one would need a prompt for every
 * account. There the vault's records are sealed with a random AES-256 key that is stored only wrapped by a [PerUseKey]: each strong biometric (the app's own unlock
 * counts) unwraps it once, and it stays in memory for 30 seconds, or until the app locks. A phone that was updated from Android 10 keeps this way.
 */
internal class VaultSession private constructor(private val context: Context) {
    companion object {
        const val WINDOW_MS = 30_000L
        /** How long after a strong biometric a keystore key with a time window must open, well inside that window. */
        private const val JUST_NOW_MS = 10_000L
        private const val WRAPPING_ALIAS = "biatec.vault.secret.v2"
        private const val WRAPPED = "secret_wrapped"
        /** In front of a record sealed with the data key. A record of the old key starts with its random nonce. */
        val MAGIC = byteArrayOf(0x42, 0x56, 0x53, 0x32, 0x9e.toByte(), 0x17, 0xc4.toByte(), 0x5b)

        @Volatile private var instance: VaultSession? = null
        fun of(context: Context): VaultSession =
            instance ?: synchronized(this) { instance ?: VaultSession(context.applicationContext).also { instance = it } }
    }

    // The markers of VaultPlugin. Never in a backup: allowBackup is off.
    val markers = context.getSharedPreferences("biatec_vault_markers", Context.MODE_PRIVATE)
    private val ks get() = PerUseKey.store
    private var dataKey: ByteArray? = null
    private var openUntil = 0L

    /** From Android 11: the key was looked at and is the strong kind. Such a key is never replaced by a weak one. */
    private var strong = false

    /** The key of the first releases, when it is one the PIN opens: made on Android 9 or 10. It exists only until its records were sealed again (see TotpVault.upgradeKeys). */
    @Synchronized
    fun hasWeakKey(): Boolean {
        if (!ks.containsAlias(VaultPlugin.SECRET_ALIAS)) return false
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return true
        if (strong) return false
        return try {
            val key = ks.getKey(VaultPlugin.SECRET_ALIAS, null) as? SecretKey ?: return false
            PerUseKey.isWeak(key).also { strong = !it }
        } catch (e: Exception) {
            false // Invalidated: then it was not the weak kind.
        }
    }

    @Synchronized
    fun dropWeakKey() { if (hasWeakKey()) ks.deleteEntry(VaultPlugin.SECRET_ALIAS) }

    private fun wrapped(): ByteArray? = markers.getString(WRAPPED, null)?.let { Base64.decode(it, Base64.NO_WRAP) }

    /** Whether this phone keeps its secrets this way. */
    @Synchronized
    fun applies(): Boolean = Build.VERSION.SDK_INT < Build.VERSION_CODES.R || markers.contains(WRAPPED) || hasWeakKey()

    /** Only the instrumented test sets it. */
    @Volatile internal var passedAt = -JUST_NOW_MS

    /** A strong biometric just succeeded in this app. */
    fun passed() { passedAt = SystemClock.elapsedRealtime() }

    /**
     * From Android 12 a key with a time window does not say that a new fingerprint ended it: it answers for ever that the user has to authenticate. A key that says so right after
     * a strong biometric succeeded is ended. Not on a locked phone, where the key refuses for that reason.
     */
    fun mustOpenNow(): Boolean = SystemClock.elapsedRealtime() - passedAt < JUST_NOW_MS && !hasWeakKey() &&
        !(context.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager).isDeviceLocked

    /** To be asked right after a strong biometric: the keystore's own secret key is there and does not open for it. */
    fun refuses(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R || !mustOpenNow() || !ks.containsAlias(VaultPlugin.SECRET_ALIAS)) return false
        return try {
            PerUseKey.newCipher().apply { init(Cipher.ENCRYPT_MODE, ks.getKey(VaultPlugin.SECRET_ALIAS, null)) }.doFinal()
            false
        } catch (e: UserNotAuthenticatedException) {
            true
        } catch (e: Exception) {
            false
        }
    }

    /** The secret key stopped working because the biometrics changed, as far as the keystore says so by itself (see [mustOpenNow]). */
    @Synchronized
    fun isLost(): Boolean = when {
        markers.contains(WRAPPED) -> PerUseKey.isDead(WRAPPING_ALIAS, true)
        hasWeakKey() -> false
        else -> PerUseKey.isDead(VaultPlugin.SECRET_ALIAS, markers.getBoolean("secret", false))
    }

    /** What a prompt has to authenticate to open the vault: the cipher for its CryptoObject. */
    class Opening(val cipher: Cipher, val firstTime: Boolean)

    /** Throws KeyPermanentlyInvalidatedException when the biometrics changed. */
    @Synchronized
    fun opening(): Opening {
        val sealed = wrapped()
        val cipher = PerUseKey.newCipher()
        if (sealed == null) {
            // Secrets were sealed on this phone and their key is gone: a new one would hide that it is lost.
            if (markers.getBoolean("secret", false) && !hasWeakKey()) throw KeyPermanentlyInvalidatedException("The key is gone")
            // Nothing was ever wrapped with a key that may be left from an interrupted start.
            if (ks.containsAlias(WRAPPING_ALIAS)) ks.deleteEntry(WRAPPING_ALIAS)
            cipher.init(Cipher.ENCRYPT_MODE, PerUseKey.make(WRAPPING_ALIAS))
            return Opening(cipher, true)
        }
        val key = try {
            ks.getKey(WRAPPING_ALIAS, null) as? SecretKey
        } catch (e: UnrecoverableKeyException) {
            null
        } ?: throw KeyPermanentlyInvalidatedException("The key is gone")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, sealed.copyOfRange(0, 12)))
        return Opening(cipher, false)
    }

    /** The strong biometric succeeded for [opening]: the data key is unwrapped (or made, the first time) and usable for the window. */
    @Synchronized
    fun opened(opening: Opening) {
        val sealed = wrapped()
        val raw = if (opening.firstTime) {
            // Another prompt was first: its key is the one the records are sealed with.
            if (sealed != null) return
            val fresh = ByteArray(32).also { SecureRandom().nextBytes(it) }
            val out = opening.cipher.iv + opening.cipher.doFinal(fresh)
            // On the disk before anything is sealed with it.
            if (!markers.edit().putString(WRAPPED, Base64.encodeToString(out, Base64.NO_WRAP)).putBoolean("secret", true).commit()) {
                throw IllegalStateException("The key could not be stored")
            }
            fresh
        } else {
            opening.cipher.doFinal(sealed!!, 12, sealed.size - 12)
        }
        end()
        dataKey = raw
        openUntil = SystemClock.elapsedRealtime() + WINDOW_MS
    }

    /** The data key while the window is open, else null. */
    @Synchronized
    fun key(): SecretKey? {
        val raw = dataKey ?: return null
        if (SystemClock.elapsedRealtime() >= openUntil) {
            end()
            return null
        }
        return SecretKeySpec(raw, "AES")
    }

    @Synchronized
    fun end() {
        dataKey?.fill(0)
        dataKey = null
        openUntil = 0
    }

    /** Removes every form of the secret key. */
    @Synchronized
    fun deleteKeys() {
        end()
        strong = false
        for (alias in listOf(VaultPlugin.SECRET_ALIAS, WRAPPING_ALIAS)) if (ks.containsAlias(alias)) ks.deleteEntry(alias)
    }
}

/**
 * Notices, without asking the user anything, that a fingerprint or face was added or removed since the app was last opened with one.
 *
 * A key of its own that the change ends is the sign (no data is sealed with it). An install from before it has none yet: there the approval key and the vault's key are asked, and the
 * key is made at the next successful unlock.
 */
internal class BiometricBinding(context: Context) {
    private companion object {
        const val ALIAS = "biatec.lock.v1"
        const val ARMED = "armed"
        const val GONE = "biometrics_gone"
    }

    private val markers = context.applicationContext.getSharedPreferences("biatec_lock_markers", Context.MODE_PRIVATE)
    private val deviceMarkers = context.applicationContext.getSharedPreferences("biatec_device_key_markers", Context.MODE_PRIVATE)
    private val vault = VaultSession.of(context)
    private val armed get() = markers.getBoolean(ARMED, false)
    private val hadApprovalKey get() = deviceMarkers.getBoolean("approval_created", false)
    private val hadVaultKey get() = vault.markers.getBoolean("secret", false)

    @Synchronized
    fun changed(): Boolean {
        val changed = when {
            armed -> PerUseKey.isDead(ALIAS, true)
            markers.getBoolean(GONE, false) -> true
            else -> PerUseKey.isDead("biatec.device.approval.v2", hadApprovalKey) || vault.isLost()
        }
        // The old vault key of Android 9 and 10 does not notice the change by itself. It must not outlive it.
        if (changed) vault.dropWeakKey()
        return changed
    }

    /** No biometric is enrolled any more. A phone that had one when its keys were made has a changed set from now on, also where the key itself would not tell. */
    @Synchronized
    fun noneEnrolled() {
        if (!armed && (hadApprovalKey || hadVaultKey)) markers.edit().putBoolean(GONE, true).commit()
    }

    /** A strong biometric just succeeded. False when only that shows that the enrolled set changed: at the first unlock after an update, where the vault's key tells it (from then on [changed] says so). */
    @Synchronized
    fun arm(): Boolean {
        // Known to have changed: this is the user going on from there (`LockController.verifyForRestore`).
        if (armed || changed()) return true
        if (vault.refuses()) {
            markers.edit().putBoolean(GONE, true).commit()
            return false
        }
        make()
        return true
    }

    /** The data that belonged to the old set was given up or replaced: the biometrics enrolled now are the ones that count. */
    @Synchronized
    fun accept() {
        markers.edit().clear().commit()
        make()
    }

    private fun make() {
        try {
            if (PerUseKey.store.containsAlias(ALIAS)) PerUseKey.store.deleteEntry(ALIAS)
            PerUseKey.make(ALIAS)
            markers.edit().putBoolean(ARMED, true).commit()
        } catch (e: Exception) {
            // Tried again at the next unlock; until then the other keys are asked.
        }
    }
}
