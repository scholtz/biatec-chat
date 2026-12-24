package io.biatec.authenticator

import android.app.Activity
import android.app.ActivityManager
import android.content.Intent
import android.net.Uri
import android.os.Bundle

/**
 * Whether [address] is one of the [redirects], without a query or with one AppAuth can read. They are whole addresses (scheme, host and path), so nothing else can match.
 *
 * AppAuth reads the whole query before it compares `state`, and throws, which ends the app, on an empty `state` or `code`, on an `expires_in` that is no number and
 * on a parameter whose name is written with an escape. The parameters in [NOT_IN_A_CODE_ANSWER] never belong to the login of this app (a code with PKCE).
 */
internal fun isLoginAnswer(address: String, redirects: Array<String>): Boolean {
    if (address in redirects) return true
    val redirect = redirects.firstOrNull { address.startsWith("$it?") } ?: return false
    return address.substring(redirect.length + 1).substringBefore('#').split('&').all {
        val name = it.substringBefore('=')
        PLAIN_NAME.matches(name) && name !in NOT_IN_A_CODE_ANSWER && (name !in NEVER_EMPTY || it.substringAfter('=', "").isNotEmpty())
    }
}

private val PLAIN_NAME = Regex("[A-Za-z0-9_.-]+")
private val NEVER_EMPTY = setOf("state", "code")
private val NOT_IN_A_CODE_ANSWER = setOf("token_type", "access_token", "id_token", "expires_in")

/**
 * Where the browser returns after the in-app login. It has no screen: it hands the address to AppAuth's receiver in the app's own task and closes.
 *
 * AppAuth's receiver cannot take the browser's intent itself. The browser starts it in a new task, and from there Android finds the sign-in that is waiting
 * only through a task affinity the activities share. This app has none on purpose (`android:taskAffinity=""` in the manifest): any app can declare the same
 * affinity, and up to Android 10 it then gets its activity into this app's task (StrandHogg). So the task is named here instead of being looked up:
 * [ActivityManager.AppTask] reaches the tasks of this app only.
 *
 * Any app can start this activity, as it could AppAuth's receiver. Only a return address of this build is passed on ([isLoginAnswer]); anything else closes the
 * activity and leaves a waiting sign-in alone (AppAuth crashes on an opaque address, such as `mailto:x`, and on some queries). An app that knows the return address can still end
 * a waiting sign-in: AppAuth takes an answer with `error=` before it looks at `state`. It cannot complete one: an answer without an error needs the right `state`.
 */
class LoginRedirectActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // As text, and parsed again below: another app can send a Uri object that reads like a return address but is opaque inside.
        val answer = intent.data?.toString()
        if (answer == null || !isLoginAnswer(answer, BuildConfig.LOGIN_REDIRECTS)) {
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
