package app.cogwheel.conduit

import android.content.Intent
import android.net.Uri
import app.cogwheel.conduit.push.PushTaps
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], manifest = Config.NONE)
class WaitingRequestsTest {
    private val assistant = AssistantLaunchQueue()
    private val links = ConduitLinks()

    /** What still waits for Dart once [intent] came after all three ways in. */
    private fun waitingAfter(intent: Intent?): List<String> {
        assistant.reset()
        assistant.offer(AssistantLaunchAction("startNewChat", null))
        links.keep(link("conduit://chat/c1"), isRecreated = false)
        PushTaps.stash(PlatformPushTap(scope = "owui:acct-1", payloadJson = "{}"))
        dropWaitingRequests(intent, assistant, links)
        return listOfNotNull(
            assistant.startListening()?.let { "assistant" },
            links.take()?.let { "link" },
            PushTaps.takeLaunchTap()?.let { "tap" }
        )
    }

    private fun link(address: String) = Intent(Intent.ACTION_VIEW, Uri.parse(address))

    @Test
    fun whateverIsAskedForLaterDropsWhatStillWaits() {
        for ((what, intent) in mapOf(
            "a link" to link("conduit://chat/c2"),
            "the assistant or a tile" to
                Intent().putExtra(AssistantLaunchAction.EXTRA_START_NEW_CHAT, true),
            "a push" to Intent(PushTaps.ACTION),
            "a local notification" to Intent("SELECT_NOTIFICATION"),
            "the widget" to Intent("es.antonborri.home_widget.action.LAUNCH"),
            "a quick action" to
                Intent(Intent.ACTION_RUN).putExtra("some unique action key", "new_chat"),
            "a share" to Intent(Intent.ACTION_SEND)
        )) {
            assertEquals(what, emptyList<String>(), waitingAfter(intent))
        }
    }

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
