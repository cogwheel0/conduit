package app.cogwheel.conduit

import android.content.Context
import android.content.Intent
import app.cogwheel.conduit.push.PushTaps

/** What the quick actions plugin puts a shortcut's type under. */
private const val QUICK_ACTION_EXTRA = "some unique action key"

/** What the local notifications plugin opens the app with for a tap. */
private const val LOCAL_NOTIFICATION_ACTION = "SELECT_NOTIFICATION"

/**
 * Drops what was asked for before [intent] and still waits for Dart, when
 * [intent] asks for something too, and whoever reads it takes it: Dart collects
 * each way in on its own, in no order of their arrival, and what is asked last
 * has to win. The plugins hold only the activity's latest intent. Something
 * shared is never dropped.
 */
internal fun dropWaitingRequests(
    context: Context,
    intent: Intent?,
    assistant: AssistantLaunchQueue,
    links: ConduitLinks
) {
    if (intent == null || !isTaken(context, intent)) return
    assistant.drop()
    links.take()
    PushTaps.drop()
}

private fun isTaken(context: Context, intent: Intent): Boolean {
    // Recents replays the intent the app was opened with.
    if (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return false
    return when (intent.action) {
        Intent.ACTION_SEND,
        Intent.ACTION_SEND_MULTIPLE ->
            intent.hasExtra(Intent.EXTRA_TEXT) || intent.hasExtra(Intent.EXTRA_STREAM)
        HOME_WIDGET_LAUNCH_ACTION,
        LOCAL_NOTIFICATION_ACTION -> true
        PushTaps.ACTION -> PushTaps.read(context, intent) != null
        Intent.ACTION_VIEW -> ConduitLinks.opens(intent)
        else -> !intent.getStringExtra(QUICK_ACTION_EXTRA).isNullOrEmpty() ||
            AssistantLaunchAction.isIn(intent, context.cacheDir)
    }
}
