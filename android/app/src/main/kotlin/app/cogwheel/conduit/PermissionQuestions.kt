package app.cogwheel.conduit

import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import androidx.core.app.ActivityCompat

/**
 * What the app has asked Android's permission for. Android takes its question
 * away when the app is opened anew over it (a link, a notification, the
 * widget), and then answers with nothing. A plugin that gets that can wait for
 * ever (permission_handler does), so it gets what it means: not allowed, this
 * time.
 */
internal class PermissionQuestions : ActivityCompat.PermissionCompatDelegate {
    private val asked = mutableMapOf<Int, Array<out String>>()

    override fun requestPermissions(
        activity: Activity,
        permissions: Array<out String>,
        requestCode: Int
    ): Boolean {
        asked[requestCode] = permissions
        // Android asks, as ever.
        return false
    }

    override fun onActivityResult(
        activity: Activity,
        requestCode: Int,
        resultCode: Int,
        data: Intent?
    ): Boolean = false

    /** Android's answer to [requestCode], for the plugins. */
    fun answer(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ): Pair<Array<out String>, IntArray> {
        val question = asked.remove(requestCode)
        if (permissions.isNotEmpty() || question == null) return permissions to grantResults
        return question to IntArray(question.size) { PackageManager.PERMISSION_DENIED }
    }
}
