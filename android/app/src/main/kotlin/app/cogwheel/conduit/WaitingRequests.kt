package app.cogwheel.conduit

import android.content.Intent
import app.cogwheel.conduit.push.PushTaps

/** What the quick actions plugin puts a shortcut's type under. */
private const val QUICK_ACTION_EXTRA = "some unique action key"

/** What the local notifications plugin opens the app with for a tap. */
private const val LOCAL_NOTIFICATION_ACTION = "SELECT_NOTIFICATION"

/**
 * What waits for Dart to ask for it: the assistant's request, a link, and a
 * tapped push ([PushTaps]). Dart collects each on its own, in no order of their
 * arrival, and what is asked last has to win. So whoever takes a new one drops
 * all that waited ([drop]), and nobody does for one that is refused.
 *
 * Something shared drops nothing: Dart asks for it after all of these.
 */
internal class WaitingRequests {
    val assistant = AssistantLaunchQueue(::drop)
    val links = ConduitLinks(::drop)

    fun drop() {
        assistant.drop()
        links.take()
        PushTaps.drop()
    }

    /**
     * The activity was opened with [intent]. A plugin that takes it holds only
     * the activity's latest one, and takes any with its mark.
     */
    fun opened(intent: Intent?) {
        // Recents replays the intent the app was opened with.
        if (intent == null ||
            intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0
        ) return
        val forAPlugin = intent.action == HOME_WIDGET_LAUNCH_ACTION ||
            intent.action == LOCAL_NOTIFICATION_ACTION ||
            !intent.getStringExtra(QUICK_ACTION_EXTRA).isNullOrEmpty()
        if (forAPlugin) drop()
    }
}
