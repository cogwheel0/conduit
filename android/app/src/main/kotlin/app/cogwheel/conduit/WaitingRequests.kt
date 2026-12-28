package app.cogwheel.conduit

import android.content.Intent
import android.net.Uri
import app.cogwheel.conduit.push.PushTaps

/** What the quick actions plugin puts a shortcut's type under. */
private const val QUICK_ACTION_EXTRA = "some unique action key"

/** The shortcuts Dart sets, and does something for (`QuickActionsCoordinator`). */
private val QUICK_ACTIONS = setOf("conduit_new_chat", "conduit_voice_call")

/** The widget's addresses Dart does something for (`HomeWidgetCoordinator`). */
private val WIDGET_ACTIONS = setOf("new_chat", "mic", "camera", "photos", "clipboard")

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
     * The activity was opened with [intent], as the plugins get it. They hand
     * on any with their mark; the ones Dart does nothing for drop nothing.
     */
    fun opened(intent: Intent?) {
        // Recents replays the intent the app was opened with.
        if (intent == null ||
            intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0
        ) return
        val taken = intent.action == HOME_WIDGET_LAUNCH_ACTION && widgetOpens(intent.data) ||
            intent.action == LOCAL_NOTIFICATION_ACTION ||
            intent.getStringExtra(QUICK_ACTION_EXTRA) in QUICK_ACTIONS
        if (taken) drop()
    }

    /** One that names nothing opens a new chat, and Dart gives links on. */
    private fun widgetOpens(address: Uri?): Boolean {
        val asked = address?.host?.ifEmpty { null } ?: address?.pathSegments?.firstOrNull()
        return asked.isNullOrEmpty() || asked in WIDGET_ACTIONS || asked in LINK_HOSTS
    }
}
