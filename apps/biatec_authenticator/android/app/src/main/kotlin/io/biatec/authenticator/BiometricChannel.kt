package io.biatec.authenticator

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Handler
import android.os.Looper
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricManager.Authenticators.BIOMETRIC_STRONG
import androidx.biometric.BiometricPrompt
import androidx.core.content.ContextCompat
import androidx.fragment.app.FragmentActivity
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * The app's biometric lock (channel io.biatec.authenticator/biometric): a strong biometric and nothing else.
 *
 * BiometricPrompt runs with BIOMETRIC_STRONG (Class 3) only. DEVICE_CREDENTIAL is never allowed, so the phone's PIN, pattern or password
 * cannot open the app, and the prompt has a Cancel button instead of a "use PIN" fallback. local_auth is not used because its biometric-only
 * mode also accepts weak (Class 2) biometrics. Nothing is logged: not a result, not an error text.
 *
 * status -> available | changed | unclear | none_enrolled | no_hardware | unavailable. changed: a biometric is enrolled, but the enrolled set is not the one the app was last opened
 *   with (BiometricBinding). It is noticed without a prompt. unclear: the keystore does not say whether it is.
 * authenticate(reason) -> success | unclear | cancelled | failed | lockout | none_enrolled | unavailable. unclear: the biometric succeeded, but the keys do not say whether it belongs to
 *   the set they were made for (the vault's key does not open for it). Nothing was noted or deleted.
 * cancel closes the prompt the app has open, whichever part of the app asked (the app locked under it).
 * accept makes the biometrics enrolled now the ones that count, after the data of the old set was given up or replaced.
 * forget deletes what is kept about the enrolled set ("Erase everything").
 * Calls screenLocked on the channel when the screen turns off.
 */
class BiometricChannel(private val context: Context) : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null
    private var activity: FragmentActivity? = null
    private var receiver: BroadcastReceiver? = null

    private val binding by lazy { BiometricBinding(context) }
    private val vault by lazy { VaultSession.of(context) }

    // The keystore takes its time: off the platform thread, and the answer is posted back to it.
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    private fun <T> off(work: () -> T, then: (T) -> Unit, failed: () -> Unit) = worker.execute {
        val value = try { Result.success(work()) } catch (e: Throwable) { Result.failure(e) }
        main.post { value.fold({ then(it) }, { failed() }) }
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val ch = MethodChannel(binding.binaryMessenger, "io.biatec.authenticator/biometric")
        ch.setMethodCallHandler(this)
        channel = ch
        // The screen turning off locks the app, whatever the background delay is.
        receiver = object : BroadcastReceiver() {
            override fun onReceive(c: Context, intent: Intent) {
                if (intent.action == Intent.ACTION_SCREEN_OFF) ch.invokeMethod("screenLocked", null)
            }
        }
        // Not exported: only the system's own screen-off broadcast is wanted.
        ContextCompat.registerReceiver(context, receiver, IntentFilter(Intent.ACTION_SCREEN_OFF), ContextCompat.RECEIVER_NOT_EXPORTED)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        receiver?.let { try { context.unregisterReceiver(it) } catch (e: IllegalArgumentException) { /* already gone */ } }
        receiver = null
        channel?.setMethodCallHandler(null)
        channel = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) { activity = binding.activity as? FragmentActivity }
    override fun onDetachedFromActivityForConfigChanges() { activity = null }
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) { activity = binding.activity as? FragmentActivity }
    override fun onDetachedFromActivity() { activity = null }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "status" -> off({ bound(status()) }, { result.success(it) }, { result.success("unavailable") })
            "cancel" -> { OpenPrompt.cancel(); vault.end(); result.success(null) }
            "accept" -> off({ binding.accept() }, { result.success(null) }, { result.error("keystore_error", "The keystore could not do that", null) })
            "forget" -> off({ binding.forget() }, { result.success(null) }, { result.error("keystore_error", "The keystore could not do that", null) })
            // The words of the prompt come from Dart, in the app's language. The system refuses an empty title or button, so without them nothing is asked.
            "authenticate" -> {
                val reason = call.argument<String>("reason")
                val cancel = call.argument<String>("cancel")
                if (reason.isNullOrBlank() || cancel.isNullOrBlank()) return result.error("bad_args", "reason and cancel are required", null)
                authenticate(reason, cancel, result)
            }
            else -> result.notImplemented()
        }
    }

    private fun status(): String = when (BiometricManager.from(context).canAuthenticate(BIOMETRIC_STRONG)) {
        BiometricManager.BIOMETRIC_SUCCESS -> "available"
        BiometricManager.BIOMETRIC_ERROR_NONE_ENROLLED -> "none_enrolled"
        BiometricManager.BIOMETRIC_ERROR_NO_HARDWARE -> "no_hardware"
        else -> "unavailable"
    }

    /** [status], and whether the enrolled set is still the one the app was opened with. */
    private fun bound(status: String): String {
        if (status == "none_enrolled") binding.noneEnrolled { status() == "none_enrolled" }
        if (status != "available") return status
        return when (binding.check()) {
            EnrolledSet.SAME -> status
            // The keystore also calls a key dead while it cannot reach the sensor.
            EnrolledSet.CHANGED -> status().let { if (it == "available") "changed" else it }
            // An install from before the binding: the prompt comes first, because the vault's key says more right after it (BiometricBinding.arm).
            EnrolledSet.UNCLEAR -> if (binding.armed) "unclear" else status
        }
    }

    private fun authenticate(reason: String, cancel: String, result: MethodChannel.Result) {
        val host = activity ?: return result.success("unavailable")
        when (status()) {
            "none_enrolled" -> return result.success("none_enrolled")
            "no_hardware", "unavailable" -> return result.success("unavailable")
        }
        // The answer is sent once, whatever the prompt does afterwards.
        val done = AtomicBoolean(false)
        fun answer(value: String) { if (done.compareAndSet(false, true)) result.success(value) }
        val info = BiometricPrompt.PromptInfo.Builder()
            .setTitle(reason)
            .setNegativeButtonText(cancel)
            .setAllowedAuthenticators(BIOMETRIC_STRONG)
            .setConfirmationRequired(false)
            .build()
        val asked = OpenPrompt.cancels
        var opening: VaultSession.Opening? = null
        val callback = object : BiometricPrompt.AuthenticationCallback() {
            override fun onAuthenticationSucceeded(r: BiometricPrompt.AuthenticationResult) = off({
                vault.passed()
                val clear = binding.arm(opening)
                // Android 9 and 10: this one prompt opens the vault as well, so its codes need no second one. A failure leaves that to the vault, which then asks by itself.
                // Does nothing when [arm] opened it already.
                if (clear) try { opening?.let { vault.opened(it) } } catch (e: Exception) { /* the vault asks */ }
                clear
            }, { answer(if (it) "success" else "unclear") }, { answer("failed") })

            // A single mismatch keeps the prompt open; the platform counts the tries and locks out.
            override fun onAuthenticationError(code: Int, message: CharSequence) = answer(
                when (code) {
                    BiometricPrompt.ERROR_USER_CANCELED, BiometricPrompt.ERROR_NEGATIVE_BUTTON, BiometricPrompt.ERROR_CANCELED -> "cancelled"
                    BiometricPrompt.ERROR_LOCKOUT, BiometricPrompt.ERROR_LOCKOUT_PERMANENT -> "lockout"
                    BiometricPrompt.ERROR_NO_BIOMETRICS -> "none_enrolled"
                    BiometricPrompt.ERROR_HW_NOT_PRESENT, BiometricPrompt.ERROR_HW_UNAVAILABLE -> "unavailable"
                    else -> "failed"
                }
            )
        }
        fun show() = OpenPrompt.show(host, info, opening?.let { BiometricPrompt.CryptoObject(it.cipher) }, asked, callback) { busy -> answer(if (busy) "failed" else "cancelled") }
        // Without the cipher when the vault's key is dead or cannot be read or made. The app's own check does not depend on it.
        off({ if (vault.applies()) vault.opening(asked) else null }, { opening = it; show() }, { show() })
    }
}
