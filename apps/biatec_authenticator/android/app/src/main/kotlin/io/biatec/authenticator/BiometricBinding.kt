package io.biatec.authenticator

import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyInfo
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.security.keystore.UserNotAuthenticatedException
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import androidx.biometric.BiometricPrompt
import androidx.core.content.ContextCompat
import androidx.fragment.app.FragmentActivity
import java.io.File
import java.io.FileNotFoundException
import java.io.FileOutputStream
import java.io.IOException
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
//
// The rule for all of it: a key, a code or a note that the biometrics changed is only deleted or written on a sign that cannot mean anything else. A keystore that does not answer,
// a key that refuses for a reason it does not name and a disk that does not save are [KeystoreUnavailable]: the app stays closed and everything is kept. A question deletes nothing.

/** The keystore did not give an answer that says anything about the key. It may the next time. */
internal class KeystoreUnavailable : Exception()

/** The one way to a biometric prompt. It holds the prompt that is open, so that there is never a second one, and a lock closes it: a prompt never stays above the lock screen. */
internal object OpenPrompt {
    private class Open(val host: FragmentActivity, val closed: () -> Unit) {
        lateinit var prompt: BiometricPrompt
        /** [cancel] closed it and its request was answered. BiometricPrompt still has to take it down, and drops a new request until it has. */
        var closing = false
    }

    private var open: Open? = null
    private val main = Handler(Looper.getMainLooper())
    private const val WAIT_MS = 100L
    private const val WAITS = 30

    /** How often [cancel] was called. Read it when a request for a prompt comes in, and give it to [show]. */
    @Volatile var cancels = 0
        private set

    /**
     * Shows a prompt, from the main thread. The request is always answered, once: by [callback], or by [refused] when there is no prompt or a lock closed it. [refused] is told whether
     * another prompt was open; else the app locked since the request came in ([asked]) or is in the background, where BiometricPrompt drops a request without a word.
     */
    fun show(host: FragmentActivity, info: BiometricPrompt.PromptInfo, crypto: BiometricPrompt.CryptoObject?, asked: Int,
             callback: BiometricPrompt.AuthenticationCallback, refused: (busy: Boolean) -> Unit) = attempt(host, info, crypto, asked, callback, refused, 0)

    private fun attempt(host: FragmentActivity, info: BiometricPrompt.PromptInfo, crypto: BiometricPrompt.CryptoObject?, asked: Int,
                        callback: BiometricPrompt.AuthenticationCallback, refused: (busy: Boolean) -> Unit, waited: Int) {
        if (asked != cancels || host.isDestroyed || host.supportFragmentManager.isStateSaved) return refused(false)
        val before = open
        if (before != null && !before.host.isDestroyed) {
            if (!before.closing) return refused(true)
            if (waited < WAITS) {
                main.postDelayed({ attempt(host, info, crypto, asked, callback, refused, waited + 1) }, WAIT_MS)
                return
            }
        }
        val mine = Open(host) { refused(false) }
        mine.prompt = BiometricPrompt(host, ContextCompat.getMainExecutor(host), object : BiometricPrompt.AuthenticationCallback() {
            override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) {
                // From here on a lock does not take back what the user confirmed (a decision being signed). After a lock it is the other way round: this finger counts for nothing.
                if (open === mine) open = null
                if (!mine.closing) callback.onAuthenticationSucceeded(result)
            }

            override fun onAuthenticationError(code: Int, message: CharSequence) {
                if (open === mine) open = null
                if (!mine.closing) callback.onAuthenticationError(code, message)
            }
        })
        open = mine
        try {
            if (crypto == null) mine.prompt.authenticate(info) else mine.prompt.authenticate(info, crypto)
        } catch (e: Throwable) {
            open = null
            refused(false)
        }
    }

    /** From the main thread. Requests that are on their way are not shown any more, and the prompt that is open closes. */
    fun cancel() {
        cancels++
        val now = open ?: return
        if (now.closing) return
        now.closing = true
        now.prompt.cancelAuthentication()
        now.closed()
    }
}

/** The keystore, asked so that "no such key" and "the biometrics changed" are never confused with "no answer". */
internal object PerUseKey {
    private const val PROBE = "biatec.lock.probe"

    /** A new one each time: one that is kept has lost its connection for good when the keystore was restarted (Android 9 to 11). */
    val store: KeyStore get() = open()

    /** Only the instrumented test changes it, to a keystore that does not answer. */
    @Volatile internal var open: () -> KeyStore = { KeyStore.getInstance("AndroidKeyStore").apply { load(null) } }

    fun newCipher(): Cipher = Cipher.getInstance("AES/GCM/NoPadding")

    /** The key [alias], or null when there is none. Throws KeyPermanentlyInvalidatedException when the keystore says that, and [KeystoreUnavailable] when it says nothing clear. */
    fun find(alias: String): Key? {
        // Null is also what Android 9 to 11 answer when the keystore cannot be reached: it counts only when the keystore answers before and after.
        repeat(2) {
            read(alias)?.let { return it }
            if (!answers()) throw KeystoreUnavailable()
        }
        return null
    }

    private fun read(alias: String): Key? = try {
        store.getKey(alias, null)
    } catch (e: KeyPermanentlyInvalidatedException) {
        throw e
    } catch (e: UnrecoverableKeyException) {
        // Thrown for nearly every failure. The one that means "invalidated" has this text and, unlike the others, no cause (AndroidKeyStoreSpi.engineGetKey).
        if (e.cause == null && e.message == "User changed or deleted their auth credentials") throw KeyPermanentlyInvalidatedException()
        throw KeystoreUnavailable()
    } catch (e: Exception) {
        throw KeystoreUnavailable()
    }

    /** Whether the keystore finds a key that is certainly there: one of its own that nothing ends and that protects nothing. */
    private fun answers(): Boolean = try {
        store.containsAlias(PROBE) || run {
            KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
                init(KeyGenParameterSpec.Builder(PROBE, KeyProperties.PURPOSE_ENCRYPT).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
            }.generateKey()
            store.containsAlias(PROBE)
        }
    } catch (e: Exception) {
        false
    }

    /** For "Erase everything": a later question makes it again. */
    fun deleteProbe() = delete(PROBE)

    /** No such key is not an error. Not asked for first: the keystore also says "not there" of a key it cannot read, and that one has to go too. */
    fun delete(alias: String) = store.deleteEntry(alias)

    /** Makes the AES key [alias], which needs a strong biometric for EVERY use and dies when the enrolled set changes, on every Android version. What the keystore made of it is read back: a key that is not bound to the biometrics is deleted, never used. */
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
            delete(alias)
            throw IllegalStateException("The key is not bound to the biometrics")
        }
        return key
    }

    private fun info(key: SecretKey) = SecretKeyFactory.getInstance(key.algorithm, "AndroidKeyStore").getKeySpec(key, KeyInfo::class.java) as KeyInfo

    /** Null when this Android version does not say (before 12). */
    fun inStrongBox(key: SecretKey): Boolean? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) info(key).securityLevel == KeyProperties.SECURITY_LEVEL_STRONGBOX else null

    private fun isBound(key: SecretKey): Boolean = info(key).let {
        it.isUserAuthenticationRequired && it.isInvalidatedByBiometricEnrollment && it.userAuthenticationValidityDurationSeconds <= 0
    }

    /** True for a key the phone's PIN opens too, or that a new fingerprint does not end. */
    fun isWeak(key: SecretKey): Boolean = !info(key).isInvalidatedByBiometricEnrollment

    /**
     * Whether the key [alias] stopped working because the biometrics changed: the keystore says so when it is used, or it is gone although it was [made] here.
     * Asks the user for nothing. A key with a time window ([timed]) usually wants the user first, which says nothing. Everything else that is unclear is [KeystoreUnavailable].
     */
    fun isDead(alias: String, made: Boolean, timed: Boolean = false): Boolean {
        try {
            val key = find(alias) ?: return made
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
            return false
        } catch (e: KeyPermanentlyInvalidatedException) {
            return true
        } catch (e: UserNotAuthenticatedException) {
            if (timed) return false
            throw KeystoreUnavailable()
        } catch (e: KeystoreUnavailable) {
            throw e
        } catch (e: Exception) {
            throw KeystoreUnavailable()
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
        const val WRAPPING_ALIAS = "biatec.vault.secret.v2"
        private const val MEASURE_ALIAS = "biatec.vault.measure"
        /** The wrapped data key, in the folder that is never backed up. */
        const val WRAPPED_FILE = "biatec_vault_key"
        /** The marker of [beforeMaking]. */
        const val UNPROVEN = "unproven"
        /** In front of a record sealed with the data key. A record of the old key starts with its random nonce. */
        val MAGIC = byteArrayOf(0x42, 0x56, 0x53, 0x32, 0x9e.toByte(), 0x17, 0xc4.toByte(), 0x5b)

        @Volatile private var instance: VaultSession? = null
        fun of(context: Context): VaultSession =
            instance ?: synchronized(this) { instance ?: VaultSession(context.applicationContext).also { instance = it } }
    }

    // The markers of VaultPlugin. Never in a backup: allowBackup is off.
    val markers = context.getSharedPreferences("biatec_vault_markers", Context.MODE_PRIVATE)
    private val file = File(context.noBackupFilesDir, WRAPPED_FILE)
    private val strongBox = context.packageManager.hasSystemFeature(PackageManager.FEATURE_STRONGBOX_KEYSTORE)
    private val main = Handler(Looper.getMainLooper())
    private var dataKey: ByteArray? = null
    /** The stored form [dataKey] was opened from. */
    private var openedFrom: ByteArray? = null
    private var openUntil = 0L

    /** The opening that made the wrapping key that is there now. One made before it wraps with a key that is gone. */
    internal var first: Opening? = null

    /** Tests shorten it. */
    @Volatile internal var windowMs = WINDOW_MS

    /** From Android 11: the key was looked at and is the strong kind. Such a key is never replaced by a weak one. */
    private var strong = false

    /** The key of the first releases, when it is one the PIN opens: made on Android 9 or 10. It exists only until its records were sealed again (see TotpVault.upgradeKeys). */
    @Synchronized
    fun hasWeakKey(): Boolean {
        if (strong) return false
        val key = try {
            PerUseKey.find(VaultPlugin.SECRET_ALIAS) as? SecretKey ?: return false
        } catch (e: KeyPermanentlyInvalidatedException) {
            return false
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return true
        return try {
            PerUseKey.isWeak(key).also { strong = !it }
        } catch (e: Exception) {
            throw KeystoreUnavailable()
        }
    }

    /** Deletes the old key. With [sealedAgain] there are records, which open only with the data key: it has to be on the disk, and the key that wraps it in the keystore. */
    @Synchronized
    fun dropWeakKey(sealedAgain: Boolean) {
        if (!hasWeakKey()) return
        if (sealedAgain && (!isStored() || PerUseKey.find(WRAPPING_ALIAS) == null)) throw KeystoreUnavailable()
        PerUseKey.delete(VaultPlugin.SECRET_ALIAS)
    }

    /** Whether the data key is on the disk (and is the one in memory, if there is one). */
    @Synchronized
    fun isStored(): Boolean {
        val stored = wrapped() ?: return false
        return dataKey == null || openedFrom.contentEquals(stored)
    }

    /** What is on the disk now. Read each time: a cache would also hold what could not be written. */
    private fun wrapped(): ByteArray? = try {
        file.readBytes().also { if (it.size != 12 + 32 + 16) throw KeystoreUnavailable() }
    } catch (e: FileNotFoundException) {
        // Also thrown when it is there and cannot be read.
        val absent = try { Os.stat(file.path); false } catch (gone: ErrnoException) { gone.errno == OsConstants.ENOENT }
        if (!absent) throw KeystoreUnavailable()
        null
    } catch (e: IOException) {
        throw KeystoreUnavailable()
    }

    private fun store(value: ByteArray) {
        val next = File(file.path + ".new")
        try {
            FileOutputStream(next).use { it.write(value); it.fd.sync() }
            Os.rename(next.path, file.path)
            Os.open(file.parent, OsConstants.O_RDONLY, 0).let { try { Os.fsync(it) } finally { Os.close(it) } }
            if (!wrapped().contentEquals(value)) throw IOException()
        } catch (e: Exception) {
            // Nothing is sealed with it yet.
            next.delete()
            file.delete()
            throw KeystoreUnavailable()
        }
    }

    /** Whether this phone keeps its secrets this way. */
    @Synchronized
    fun applies(): Boolean = Build.VERSION.SDK_INT < Build.VERSION_CODES.R || wrapped() != null || hasWeakKey()

    /** Only the instrumented test sets it. */
    @Volatile internal var passedAt = -JUST_NOW_MS

    /** A strong biometric just succeeded in this app. */
    fun passed() { passedAt = SystemClock.elapsedRealtime() }

    /**
     * A strong biometric succeeded a moment ago, so another prompt would not open a key that still says "not authenticated". Why it says so is not known: from Android 12 the answer is
     * the same for a phone that was unlocked with a weaker biometric (a key with setUnlockedDeviceRequired waits for the PIN or a strong one) and for a key that a new fingerprint ended
     * ([isEnded] tells the two apart).
     */
    fun justPassed(): Boolean = SystemClock.elapsedRealtime() - passedAt < JUST_NOW_MS

    /** True when the key [alias] opens for the biometric that just succeeded, false when it wants one, null when there is no such key. Everything else is thrown. */
    private fun opens(alias: String): Boolean? {
        val key = PerUseKey.find(alias) ?: return null
        return try {
            PerUseKey.newCipher().apply { init(Cipher.ENCRYPT_MODE, key) }.doFinal()
            true
        } catch (e: UserNotAuthenticatedException) {
            false
        }
    }

    /** Right after a strong biometric: false when the secret key is there and does not open. */
    @Synchronized
    fun opensNow(): Boolean = applies() || opens(VaultPlugin.SECRET_ALIAS) != false

    /**
     * Right after a strong biometric: whether the secret key is certainly ended by a change of the enrolled set, although it does not say so. A key just made in the same way for the set
     * enrolled now, in the same hardware, is the measure. When that one does not open either, the reason is the phone, not the key; when it does and the old one still does not, the old one belongs to another set.
     */
    @Synchronized
    fun isEnded(): Boolean {
        if (applies() || opens(VaultPlugin.SECRET_ALIAS) != false) return false
        val key = PerUseKey.find(VaultPlugin.SECRET_ALIAS) as? SecretKey ?: return false
        // Where it cannot be told which hardware holds the key, nothing is concluded.
        val inStrongBox = PerUseKey.inStrongBox(key) ?: if (strongBox) return false else false
        return try {
            VaultPlugin.generate(MEASURE_ALIAS, true, inStrongBox)
            // The measure opens before and after, so the phone was not locked and the window did not run out in between.
            opens(MEASURE_ALIAS) == true && opens(VaultPlugin.SECRET_ALIAS) == false && opens(MEASURE_ALIAS) == true
        } finally {
            PerUseKey.delete(MEASURE_ALIAS)
        }
    }

    /**
     * Right after a strong biometric: whether the secret key opened for it. A change of the enrolled set ends that key, so this proves that the set is the one it was made for.
     * The old weak key proves nothing, and neither does a key that was made for this very prompt ([opening]).
     */
    @Synchronized
    fun proves(opening: Opening?): Boolean = try {
        if (markers.getBoolean(UNPROVEN, false)) {
            false
        } else if (applies()) {
            end()
            if (opening != null && !opening.firstTime) opened(opening)
            dataKey != null
        } else {
            opens(VaultPlugin.SECRET_ALIAS) == true
        }
    } catch (e: Exception) {
        false
    }

    /**
     * To be called before a key for the secrets is made. When the enrolled set may have changed by then (the "biometrics changed" screen, the old weak key that does not notice), the new key belongs
     * to whoever is enrolled now, and that it opens proves nothing about the set the app knows. Noted on the disk before the key is there, until [trust].
     */
    @Synchronized
    fun beforeMaking() {
        val known = !hasWeakKey() && BiometricBinding(context).check() == EnrolledSet.SAME
        if (!known && !markers.edit().putBoolean(UNPROVEN, true).commit()) throw KeystoreUnavailable()
    }

    /** The set enrolled now is the known one: something else says so, or the user accepted it. */
    @Synchronized
    fun trust() {
        if (markers.getBoolean(UNPROVEN, false)) markers.edit().remove(UNPROVEN).commit()
    }

    /** The secret key stopped working because the biometrics changed, as far as the keystore says so by itself (from Android 12 it often does not, see [justPassed]). */
    @Synchronized
    fun isLost(): Boolean = when {
        wrapped() != null -> PerUseKey.isDead(WRAPPING_ALIAS, true)
        hasWeakKey() -> false
        else -> PerUseKey.isDead(VaultPlugin.SECRET_ALIAS, markers.getBoolean("secret", false), timed = true)
    }

    /** What a prompt has to authenticate to open the vault: the cipher for its CryptoObject. [asked] as in [OpenPrompt.show]. */
    class Opening(val cipher: Cipher, val firstTime: Boolean, val asked: Int = OpenPrompt.cancels)

    /** Throws KeyPermanentlyInvalidatedException when the biometrics changed. */
    @Synchronized
    fun opening(asked: Int = OpenPrompt.cancels): Opening {
        val sealed = wrapped()
        val cipher = PerUseKey.newCipher()
        if (sealed == null) {
            // Secrets were sealed on this phone and their key is gone: a new one would hide that it is lost.
            if (markers.getBoolean("secret", false) && !hasWeakKey()) throw KeyPermanentlyInvalidatedException("The key is gone")
            beforeMaking()
            // Nothing was ever wrapped with a key that may be left from an interrupted start.
            PerUseKey.delete(WRAPPING_ALIAS)
            cipher.init(Cipher.ENCRYPT_MODE, PerUseKey.make(WRAPPING_ALIAS))
            return Opening(cipher, true, asked).also { first = it }
        }
        val key = PerUseKey.find(WRAPPING_ALIAS) as? SecretKey ?: throw KeyPermanentlyInvalidatedException("The key is gone")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, sealed.copyOfRange(0, 12)))
        return Opening(cipher, false, asked)
    }

    /** The strong biometric succeeded for [opening]: the data key is unwrapped (or made, the first time) and usable for the window. Not when the app locked since it was asked for. */
    @Synchronized
    fun opened(opening: Opening) {
        if (opening.asked != OpenPrompt.cancels) return
        val sealed = wrapped()
        val from: ByteArray
        val raw = if (opening.firstTime) {
            // Another prompt was first: its key is the one the records are sealed with. Or a later one made a new wrapping key.
            if (sealed != null || opening !== first) return
            val fresh = ByteArray(32).also { SecureRandom().nextBytes(it) }
            from = opening.cipher.iv + opening.cipher.doFinal(fresh)
            // On the disk before anything is sealed with it.
            store(from)
            first = null
            // For [isLost] and [opening], should the file go. The file itself says that there is a key, so nothing hangs on this one being saved.
            markers.edit().putBoolean("secret", true).commit()
            fresh
        } else {
            from = sealed ?: return
            opening.cipher.doFinal(from, 12, from.size - 12)
        }
        end()
        dataKey = raw
        openedFrom = from
        openUntil = SystemClock.elapsedRealtime() + windowMs
        main.postDelayed(expiry, windowMs)
    }

    // Not left in memory until somebody asks for it again.
    private val expiry = Runnable { end() }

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

    /** For the tests: whether the data key is in memory, without looking at the time. */
    internal val holdsKey get() = dataKey != null

    @Synchronized
    fun end() {
        main.removeCallbacks(expiry)
        dataKey?.fill(0)
        dataKey = null
        openedFrom = null
        openUntil = 0
    }

    /** Removes every form of the secret key. */
    @Synchronized
    fun deleteKeys() {
        end()
        strong = false
        first = null
        for (alias in listOf(VaultPlugin.SECRET_ALIAS, WRAPPING_ALIAS, MEASURE_ALIAS)) PerUseKey.delete(alias)
        file.delete()
        File(file.path + ".new").delete()
        if (wrapped() != null) throw KeystoreUnavailable()
    }
}

/** What the keys say about the fingerprints and faces enrolled now. */
internal enum class EnrolledSet { SAME, CHANGED, UNCLEAR }

/**
 * Notices, without asking the user anything, that a fingerprint or face was added or removed since the app was last opened with one.
 *
 * A key of its own that the change ends is the sign (no data is sealed with it). An install from before it has none yet: there the approval key and the vault's key are asked, and the
 * key is made at the next successful unlock, when the vault's key opens too.
 */
internal class BiometricBinding(context: Context) {
    internal companion object {
        const val ALIAS = "biatec.lock.v1"
        const val ARMED = "armed"
        const val GONE = "biometrics_gone"
    }

    private val markers = context.applicationContext.getSharedPreferences("biatec_lock_markers", Context.MODE_PRIVATE)
    private val deviceMarkers = context.applicationContext.getSharedPreferences("biatec_device_key_markers", Context.MODE_PRIVATE)
    private val vault = VaultSession.of(context)
    val armed get() = markers.getBoolean(ARMED, false)
    private val hadApprovalKey get() = deviceMarkers.getBoolean("approval_created", false)
    private val hadVaultKey get() = vault.markers.getBoolean("secret", false)

    /** Only asks: nothing is deleted or noted, whatever the answer is. */
    @Synchronized
    fun check(): EnrolledSet = try {
        val changed = when {
            armed -> PerUseKey.isDead(ALIAS, true)
            markers.getBoolean(GONE, false) -> true
            // Either one says it, also when the other gives no answer.
            else -> {
                var unclear = false
                fun says(dead: () -> Boolean) = try { dead() } catch (e: Exception) { unclear = true; false }
                val dead = says { PerUseKey.isDead("biatec.device.approval.v2", hadApprovalKey) } || says { vault.isLost() }
                if (!dead && unclear) throw KeystoreUnavailable()
                dead
            }
        }
        if (changed) EnrolledSet.CHANGED else EnrolledSet.SAME
    } catch (e: Exception) {
        EnrolledSet.UNCLEAR
    }

    /** No biometric is enrolled any more. A phone that had one when its keys were made has a changed set from now on, also where the key itself would not tell. */
    @Synchronized
    fun noneEnrolled(stillNone: () -> Boolean) {
        if (armed || markers.getBoolean(GONE, false) || !(hadApprovalKey || hadVaultKey)) return
        // Asked again, so that a sensor that is only starting is not taken for one without fingers.
        SystemClock.sleep(1000)
        if (stillNone()) markers.edit().putBoolean(GONE, true).commit()
    }

    /**
     * A strong biometric just succeeded, for [opening] if the prompt had one. False when the keys do not say whether it belongs to the set they were made for: the app stays closed then, and nothing is noted.
     * True also when the set is known to have changed, or this unlock shows it: [check] says that from then on, and whoever asked looks (`LockController.unlock`).
     */
    @Synchronized
    fun arm(opening: VaultSession.Opening? = null): Boolean {
        when (check()) {
            // Without the app's own key the sign is a key that goes when the user goes on from here: the note has to outlast it, until [accept].
            EnrolledSet.CHANGED -> return armed || noteChange()
            // The app's own key, or the approval key, gives no answer. The vault's key can still prove that nothing changed; then the app's own key is made again.
            EnrolledSet.UNCLEAR -> if (!vault.proves(opening) || (armed && !markers.edit().remove(ARMED).commit())) return false
            EnrolledSet.SAME -> try {
                if (armed) {
                    vault.trust()
                    return true
                }
                // When it is ended, [check] says from now on that the set changed, and the app goes on from there.
                if (!vault.opensNow()) return vault.isEnded() && noteChange()
            } catch (e: Exception) {
                return false
            }
        }
        vault.trust()
        // When it fails it is tried again at the next unlock; until then the other keys are asked.
        if (make()) markers.edit().putBoolean(ARMED, true).commit()
        return true
    }

    /** False when it did not get to the disk. */
    private fun noteChange() = markers.edit().putBoolean(GONE, true).commit()

    /** The data that belonged to the old set was given up or replaced: the biometrics enrolled now are the ones that count. */
    @Synchronized
    fun accept() {
        // The old weak key would open its codes to the new set: it is given up first, by the user (VaultPlugin "deleteKeys"), not here.
        if (vault.hasWeakKey() && check() != EnrolledSet.SAME) throw KeystoreUnavailable()
        val made = make()
        // The note of the change goes last, and in the same write.
        if (!markers.edit().clear().putBoolean(ARMED, made).commit() || check() == EnrolledSet.CHANGED) throw KeystoreUnavailable()
        vault.trust()
    }

    /** "Erase everything": nothing about the enrolled set is kept, as on a fresh install. The notes go first: with them and without the key the set would count as changed. */
    @Synchronized
    fun forget() {
        if (!markers.edit().clear().commit()) throw KeystoreUnavailable()
        PerUseKey.delete(ALIAS)
        PerUseKey.deleteProbe()
    }

    /** Makes the app's own key, in place of the one that is there. */
    private fun make(): Boolean = try {
        PerUseKey.make(ALIAS)
        true
    } catch (e: Exception) {
        false
    }
}
