package app.cogwheel.conduit

import android.content.Context
import android.content.Intent
import android.net.Uri
import app.cogwheel.conduit.push.PushTaps
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], manifest = Config.NONE)
class WaitingRequestsTest {
    private val context: Context = RuntimeEnvironment.getApplication()
    private val waiting = WaitingRequests()

    /** Each of the three that can wait, as it comes in. */
    private val before = mapOf(
        "assistant" to
            { waiting.assistant.offer(AssistantLaunchAction("startVoiceCall", null)) },
        "link" to { waiting.links.keep(link("conduit://chat/c1"), isRecreated = false) },
        "tap" to { PushTaps.stash(PlatformPushTap(scope = "owui:acct-1", payloadJson = "{}")) }
    )

    /** Which of [before] still wait once [intent] came after each, as the activity reads it. */
    private fun waitingAfter(intent: Intent?): List<String> = before.mapNotNull { (what, comes) ->
        waiting.assistant.reset()
        waiting.drop()
        comes()
        val left = waiting.links.keep(intent?.let(::Intent), isRecreated = false)
        waiting.opened(left)
        PushTaps.take(context, left, waiting::drop)?.let { PushTaps.stash(it.copy(scope = "new")) }
        left?.let { AssistantLaunchAction.take(it, context.cacheDir) }
            ?.let(waiting.assistant::offer)
        val stays = when (what) {
            "assistant" -> waiting.assistant.startListening()?.method == "startVoiceCall"
            "link" -> waiting.links.take() == "conduit://chat/c1"
            else -> PushTaps.takeLaunchTap()?.scope == "owui:acct-1"
        }
        what.takeIf { stays }
    }

    private fun link(address: String) = Intent(Intent.ACTION_VIEW, Uri.parse(address))

    @Test
    fun whateverIsAskedForLaterDropsWhatStillWaits() {
        for ((what, intent) in mapOf(
            "a link" to link("conduit://chat/c2"),
            "the assistant or a tile" to
                Intent().putExtra(AssistantLaunchAction.EXTRA_START_NEW_CHAT, true),
            "a screenshot" to screenshot(
                File(context.cacheDir, "assistant_screenshot_1.png")
                    .apply { writeBytes(byteArrayOf(1)) }
            ),
            "a push" to shadowOf(
                PushTaps.pendingIntent(context, "tag", "owui:acct-1", "{}")
            ).savedIntent,
            "a local notification" to Intent("SELECT_NOTIFICATION"),
            "the widget" to widget(null),
            "the widget's microphone" to widget("conduit://mic?homeWidget=true"),
            "a widget's link" to widget("conduit://chat/c2"),
            "a quick action" to quickAction("conduit_new_chat")
        )) {
            assertEquals(what, emptyList<String>(), waitingAfter(intent))
        }
    }

    @Test
    fun whatIsRefusedDropsNothing() {
        val all = listOf("assistant", "link", "tap")
        for ((what, intent) in mapOf(
            "a push without its token" to push(),
            "a push with another token" to
                push().putExtra("app.cogwheel.conduit.PUSH_TAP_TOKEN", "guessed"),
            "a screenshot from elsewhere" to
                screenshot(File(context.filesDir, "assistant_screenshot_1.png")),
            "a screenshot that is gone" to
                screenshot(File(context.cacheDir, "assistant_screenshot_none.png")),
            "an empty screen" to
                Intent().putExtra(AssistantLaunchAction.EXTRA_SCREEN_CONTEXT, ""),
            "a tile that asks for nothing" to
                Intent().putExtra(AssistantLaunchAction.EXTRA_START_NEW_CHAT, false),
            "an empty quick action" to quickAction(""),
            "a quick action nobody knows" to quickAction("conduit_settings"),
            "a quick action's mark on a link that opens nothing" to
                quickAction("conduit_new_chat").setAction(Intent.ACTION_VIEW)
                    .setData(Uri.parse("conduit://settings")),
            "a widget's address nobody knows" to widget("conduit://settings?homeWidget=true"),
            // Dart asks for what is shared after all of these.
            "a share" to
                Intent(Intent.ACTION_SEND).putExtra(Intent.EXTRA_TEXT, "Tide list")
        )) {
            assertEquals(what, all, waitingAfter(intent))
        }
    }

    private fun widget(address: String?) =
        Intent("es.antonborri.home_widget.action.LAUNCH", address?.let(Uri::parse))

    private fun quickAction(type: String) =
        Intent(Intent.ACTION_RUN).putExtra("some unique action key", type)

    private fun push() = Intent(PushTaps.ACTION)
        .putExtra(PushTaps.EXTRA_SCOPE, "owui:acct-1")
        .putExtra(PushTaps.EXTRA_PAYLOAD, "{}")

    private fun screenshot(file: File) =
        Intent().putExtra(AssistantLaunchAction.EXTRA_SCREENSHOT_PATH, file.path)

    @Test
    fun comingBackToTheAppDropsNothing() {
        val all = listOf("assistant", "link", "tap")
        for ((what, intent) in mapOf(
            "nothing" to null,
            "the app's icon" to Intent(Intent.ACTION_MAIN),
            "a link that opens nothing" to link("conduit://settings"),
            "Recents" to link("conduit://chat/c2")
                .addFlags(Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY)
        )) {
            assertEquals(what, all, waitingAfter(intent))
        }
    }
}
