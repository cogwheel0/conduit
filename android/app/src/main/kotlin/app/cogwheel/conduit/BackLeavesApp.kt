package app.cogwheel.conduit

import android.app.Activity
import android.content.Intent
import android.os.Build
import androidx.activity.ComponentActivity
import androidx.activity.OnBackPressedCallback

/**
 * Makes back from the first screen leave the app running, as Home does.
 *
 * Android otherwise destroys the activity, and with it the Flutter engine and
 * the call, recording or answer running in it, unless [androidKeepsTaskOnBack].
 * Back is left to Android then, as only its own handling shows the home screen
 * during the gesture.
 *
 * Call before `super.onCreate`: callbacks added later, Flutter's among them,
 * come first.
 */
internal fun ComponentActivity.keepRunningAfterBack() {
    if (androidKeepsTaskOnBack()) return
    onBackPressedDispatcher.addCallback(object : OnBackPressedCallback(true) {
        override fun handleOnBackPressed() {
            moveTaskToBack(true)
        }
    })
}

/**
 * Whether Android surely moves the task to the back itself. False costs only
 * the preview of the home screen; a wrong true ends a call.
 *
 * Android 14 to 16 ask for both a main intent and a start by the home app's
 * process: `ActivityClientController.onBackPressed` (`shouldMoveTaskToBack`
 * from 15), with `ActivityRecord.isMainIntent` and `LAUNCH_SOURCE_TYPE_HOME`,
 * in AOSP's `com.android.server.wm`. Older versions ask something else, and
 * show no preview unless a developer option is on.
 *
 * An app is not told its launch source. The referrer names the package that
 * started it, but a start from Recents repeats the first one's package without
 * being a start by the home app.
 */
private fun Activity.androidKeepsTaskOnBack(): Boolean {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) return false
    val start = intent ?: return false
    val isMainIntent = start.action == Intent.ACTION_MAIN &&
        start.categories == setOf(Intent.CATEGORY_LAUNCHER) &&
        start.data == null &&
        start.type == null
    if (!isMainIntent || start.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) {
        return false
    }
    val home = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME)
        .resolveActivity(packageManager) ?: return false
    return referrer?.scheme == "android-app" && referrer?.host == home.packageName
}
