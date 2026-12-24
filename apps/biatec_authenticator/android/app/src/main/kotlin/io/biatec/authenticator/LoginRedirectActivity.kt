package io.biatec.authenticator

import android.app.Activity
import android.app.ActivityManager
import android.content.Intent
import android.os.Bundle

/**
 * Where the browser returns after the in-app login. It has no screen: it hands the address to AppAuth's receiver in the app's own task and closes.
 *
 * AppAuth's receiver cannot take the browser's intent itself. The browser starts it in a new task, and from there Android finds the sign-in that is waiting
 * only through a task affinity the activities share. This app has none on purpose (`android:taskAffinity=""` in the manifest): any app can declare the same
 * affinity, and up to Android 10 it then gets its activity into this app's task (StrandHogg). So the task is named here instead of being looked up:
 * [ActivityManager.AppTask] reaches the tasks of this app only.
 *
 * Any app can start this activity, as it could AppAuth's receiver: AppAuth accepts an answer only when a sign-in waits and its `state` matches.
 */
class LoginRedirectActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val answer = intent.data
        val task = appTask()
        if (answer != null && task != null) {
            // By name: the class is an implementation detail of flutter_appauth, not on this module's compile classpath.
            val receiver = Intent().setClassName(this, "net.openid.appauth.RedirectUriReceiverActivity").setData(answer)
            task.startActivity(this, receiver, null)
        } else {
            // The app was closed meanwhile, so nothing waits for the answer: open the app instead of leaving the user in the browser.
            startActivity(Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        }
        // The browser usually started this in a task of its own, which must not stay in the recent apps list.
        if (isTaskRoot) finishAndRemoveTask() else finish()
    }

    /** The task the app runs in, the most recent first. A task that is only an entry in the recents list has no activity, and no sign-in waits in it. */
    private fun appTask(): ActivityManager.AppTask? =
        getSystemService(ActivityManager::class.java).appTasks.firstOrNull {
            // taskInfo throws when the task ended after the list was made.
            runCatching { it.taskInfo.baseActivity?.className }.getOrNull() == MainActivity::class.java.name
        }
}
