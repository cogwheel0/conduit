package app.cogwheel.conduit

import android.accessibilityservice.AccessibilityServiceInfo
import android.os.Build
import android.view.accessibility.AccessibilityManager

/**
 * How long a notice with a button has to stay: until it is closed for somebody who
 * reaches the button by switches, their voice or a braille display, and for
 * everybody else at least as long as Android's "Time to take action" says.
 *
 * Switch Access asks for the keys. A password manager normally does not, and may not
 * call itself an accessibility tool.
 */
internal fun noticeTime(accessibility: AccessibilityManager): Map<String, Any> {
    val untilClosed = accessibility
        .getEnabledAccessibilityServiceList(AccessibilityServiceInfo.FEEDBACK_ALL_MASK)
        .any {
            it.flags and AccessibilityServiceInfo.FLAG_REQUEST_FILTER_KEY_EVENTS != 0 ||
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && it.isAccessibilityTool
        }
    val atLeast = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
        accessibility.getRecommendedTimeoutMillis(
            0,
            AccessibilityManager.FLAG_CONTENT_TEXT or
                AccessibilityManager.FLAG_CONTENT_CONTROLS
        )
    } else {
        0
    }
    return mapOf("untilClosed" to untilClosed, "atLeastMs" to atLeast)
}
