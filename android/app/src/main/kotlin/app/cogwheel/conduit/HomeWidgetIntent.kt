package app.cogwheel.conduit

import android.content.Intent

/** What the home screen widget's plugin starts the app with, and reads. */
internal const val HOME_WIDGET_LAUNCH_ACTION = "es.antonborri.home_widget.action.LAUNCH"

/** [intent] without the widget's action when it only brings the app back from Recents. */
internal fun sanitizeHistoryHomeWidgetIntent(intent: Intent?): Intent? {
    if (intent == null || intent.action != HOME_WIDGET_LAUNCH_ACTION) {
        return intent
    }
    if ((intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) == 0) {
        return intent
    }

    return Intent(intent).apply {
        action = Intent.ACTION_MAIN
        data = null
    }
}
