package io.biatec.authenticator

import android.app.Activity
import android.app.ActivityManager
import android.content.Intent
import android.net.Uri
import android.os.Bundle

/**
 * What AppAuth gets for [address]: null when it is not one of the [redirects] (whole addresses: scheme, host and path) with a `code` or an `error`; otherwise that
 * redirect with the parameters in [ANSWER], as they were written, and nothing else.
 *
 * AppAuth reads the whole query before it compares `state`, and throws, which ends the app, on values it does not expect: an empty `state`, an `expires_in` that
 * is no number, a `scope` that begins with a space, a name written with an escape. So it only gets what the login of this app (a code with PKCE) needs.
 */
internal fun loginAnswer(address: String, redirects: Array<String>): String? {
    val redirect = redirects.firstOrNull { address.startsWith("$it?") } ?: return null
    val answer = address.substring(redirect.length + 1).substringBefore('#').split('&')
        .filter { it.substringBefore('=') in ANSWER && it.substringAfter('=', "").isNotEmpty() }
    if (answer.none { it.startsWith("code=") || it.startsWith("error=") }) return null
    return redirect + "?" + answer.joinToString("&")
}

private val ANSWER = setOf("code", "state", "error", "error_description", "error_uri")

/**
 * Where the browser returns after the in-app login. It has no screen: it hands the address to AppAuth's receiver in the app's own task and closes.
 *
 * AppAuth's receiver cannot take the browser's intent itself. The browser starts it in a new task, and from there Android finds the sign-in that is waiting
 * only through a task affinity the activities share. This app has none on purpose (`android:taskAffinity=""` in the manifest): any app can declare the same
 * affinity, and up to Android 10 it then gets its activity into this app's task (StrandHogg). So the task is named here instead of being looked up:
 * [ActivityManager.AppTask] reaches the tasks of this app only.
 *
 * Any app can start this activity, as it could AppAuth's receiver. Only a return address of this build is passed on, and of it only what a login needs ([loginAnswer]); anything else closes the
 * activity and leaves a waiting sign-in alone (AppAuth crashes on an opaque address, such as `mailto:x`, and on some queries). An app that knows the return address can still end
 * a waiting sign-in: AppAuth takes an answer with `error=` before it looks at `state`. It cannot complete one: an answer without an error needs the right `state`.
 */
class LoginRedirectActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // As text, and parsed again below: another app can send a Uri object that reads like a return address but is opaque inside.
        val answer = intent.data?.toString()?.let { loginAnswer(it, BuildConfig.LOGIN_REDIRECTS) }
        if (answer == null) {
            close()
            return
        }
        val task = appTask()
        if (task != null) {
            // By name: the class is an implementation detail of flutter_appauth, not on this module's compile classpath.
            val receiver = Intent().setClassName(this, "net.openid.appauth.RedirectUriReceiverActivity").setData(Uri.parse(answer))
            task.startActivity(this, receiver, null)
        } else {
            // The app was closed meanwhile, so nothing waits for the answer: open the app instead of leaving the user in the browser.
            startActivity(Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        }
        close()
    }

    /** The browser usually started this in a task of its own, which must not stay in the recent apps list. */
    private fun close() {
        if (isTaskRoot) finishAndRemoveTask() else finish()
    }

    /** The task the app runs in, the most recent first. A task that is only an entry in the recents list has no activity, and no sign-in waits in it. */
    private fun appTask(): ActivityManager.AppTask? =
        getSystemService(ActivityManager::class.java).appTasks.firstOrNull {
            // taskInfo throws when the task ended after the list was made.
            runCatching { it.taskInfo.baseActivity?.className }.getOrNull() == MainActivity::class.java.name
        }
}
