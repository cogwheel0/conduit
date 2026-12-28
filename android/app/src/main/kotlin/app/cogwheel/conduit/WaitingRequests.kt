package app.cogwheel.conduit

import android.content.Intent
import app.cogwheel.conduit.push.PushTaps

/** What the quick actions plugin puts a shortcut's type under. */
private const val QUICK_ACTION_EXTRA = "some unique action key"

/** What the local notifications plugin opens the app with for a tap. */
private const val LOCAL_NOTIFICATION_ACTION = "SELECT_NOTIFICATION"

/**
 * Drops what was asked for before [intent] and still waits for Dart, when
 * [intent] asks for something too: Dart collects each way in on its own, in no
 * order of their arrival, and what is asked last has to win. The plugins hold
 * only the activity's latest intent. Something shared is never dropped.
 */
internal fun dropWaitingRequests(
    intent: Intent?,
    assistant: AssistantLaunchQueue,
    links: ConduitLinks
) {
    if (intent == null || !asksForSomething(intent)) return
    assistant.drop()
    links.take()
    PushTaps.drop()
}

private fun asksForSomething(intent: Intent): Boolean {
    // Recents replays the intent the app was opened with.
    if (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return false
    return when (intent.action) {
        Intent.ACTION_SEND,
        Intent.ACTION_SEND_MULTIPLE,
        HOME_WIDGET_LAUNCH_ACTION,
        LOCAL_NOTIFICATION_ACTION,
        PushTaps.ACTION -> true
        Intent.ACTION_VIEW -> ConduitLinks.opens(intent)
        else -> intent.hasExtra(QUICK_ACTION_EXTRA) || AssistantLaunchAction.isIn(intent)
    }
}
