package app.cogwheel.conduit

import android.content.Intent
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

private const val CONDUIT_SCHEME = "conduit"

/** What a link may open. The manifest's filter names the same. */
private val LINK_HOSTS = setOf("chat", "new")

/**
 * Hands Dart the `conduit://` links Android opens the app with, as they were
 * written: a parsed address has `..` resolved into another one that looks
 * valid. Dart reads and checks them (`parseConduitLink`).
 */
internal class ConduitLinks {
    /** Kept until Dart asks, as a link can be what starts the app. */
    private var waiting: String? = null
    private var channel: MethodChannel? = null

    fun attach(messenger: BinaryMessenger) {
        channel = MethodChannel(messenger, "conduit/links").apply {
            setMethodCallHandler { call, result ->
                if (call.method == "takeLink") result.success(take()) else result.notImplemented()
            }
        }
    }

    fun take(): String? = waiting.also { waiting = null }

    /**
     * [intent] without its link, which is kept when it opens something here;
     * any other intent as it is.
     *
     * Any web page can send such a link, and with an `intent:` one extras too,
     * which mean something to this activity (a voice call, a share, a push's
     * chat). None goes on. Only [LINK_HOSTS] do: another app can name this
     * activity itself, past the manifest's filter.
     *
     * A link opens once: not again as the activity [isRecreated], nor as the
     * app is brought back from Recents.
     */
    fun keep(intent: Intent?, isRecreated: Boolean): Intent? {
        if (intent == null || intent.action != Intent.ACTION_VIEW) return intent
        val link = intent.data
        if (!link?.scheme.equals(CONDUIT_SCHEME, ignoreCase = true)) return intent
        val opensAgain = isRecreated ||
            (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0
        if (!opensAgain && opens(intent)) {
            waiting = intent.dataString
            channel?.invokeMethod("linkWaiting", null)
        }
        return Intent(Intent.ACTION_MAIN).setComponent(intent.component).setFlags(intent.flags)
    }

    companion object {
        /** Whether [intent]'s address is a link that opens something here. */
        fun opens(intent: Intent): Boolean =
            intent.data?.scheme.equals(CONDUIT_SCHEME, ignoreCase = true) &&
                intent.data?.host in LINK_HOSTS
    }
}
