package app.cogwheel.conduit

import android.content.Intent

/** What the home screen widget's plugin starts the app with, and reads. */
internal const val HOME_WIDGET_LAUNCH_ACTION = "es.antonborri.home_widget.action.LAUNCH"

private const val CONDUIT_SCHEME = "conduit"

/** What a link may open. The manifest's filter names the same. */
private val LINK_HOSTS = setOf("chat", "new")

/**
 * [intent], or for a `conduit://` link the one the widget's plugin would send
 * with it: Dart reads and checks both the same way (`parseConduitLink`).
 *
 * Any web page can send such a link, and with an `intent:` one extras too,
 * which mean something to this activity (a voice call, a share, a push's
 * chat). Only the address goes on, and only to [LINK_HOSTS]: another app can
 * name this activity itself, past the manifest's filter, and the widget's
 * microphone is none of its business.
 *
 * A link opens once: not again as the activity [isRecreated], nor as the app
 * is brought back from Recents.
 */
internal fun conduitLinkIntent(intent: Intent?, isRecreated: Boolean): Intent? {
    if (intent == null || intent.action != Intent.ACTION_VIEW) return intent
    val link = intent.data
    if (!link?.scheme.equals(CONDUIT_SCHEME, ignoreCase = true)) return intent
    val opensAgain = isRecreated ||
        (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0
    val clean = if (opensAgain || link?.host !in LINK_HOSTS) {
        Intent(Intent.ACTION_MAIN)
    } else {
        Intent(HOME_WIDGET_LAUNCH_ACTION, link)
    }
    return clean.setComponent(intent.component).setFlags(intent.flags)
}
