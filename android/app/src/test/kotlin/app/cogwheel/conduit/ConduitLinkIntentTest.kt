package app.cogwheel.conduit

import android.content.ComponentName
import android.content.Intent
import android.net.Uri
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], manifest = Config.NONE)
class ConduitLinkIntentTest {
    private val activity = ComponentName("app.cogwheel.conduit", "MainActivity")

    private fun link(address: String) =
        Intent(Intent.ACTION_VIEW, Uri.parse(address)).setComponent(activity)

    @Test
    fun aLinkGoesOnAsTheWidgetsDoWithNothingButItsAddress() {
        // What a web page can put in an `intent:` address.
        val sent = link("conduit://new?q=Hello%20there")
            .putExtra(AssistantLaunchAction.EXTRA_START_VOICE_CALL, true)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)

        val taken = conduitLinkIntent(sent, isRecreated = false)!!

        assertEquals(HOME_WIDGET_LAUNCH_ACTION, taken.action)
        assertEquals("conduit://new?q=Hello%20there", taken.dataString)
        assertEquals(activity, taken.component)
        assertEquals(Intent.FLAG_ACTIVITY_NEW_TASK, taken.flags)
        assertNull(taken.extras)
    }

    @Test
    fun aLinkOpensOnce() {
        val fromRecents = link("conduit://chat/c1")
            .addFlags(Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY)
        for (again in listOf(
            conduitLinkIntent(link("conduit://chat/c1"), isRecreated = true),
            conduitLinkIntent(fromRecents, isRecreated = false)
        )) {
            assertEquals(Intent.ACTION_MAIN, again?.action)
            assertNull(again?.data)
        }
    }

    @Test
    fun aLinkToAnythingElseOnlyBringsTheAppForward() {
        // Another app can name the activity itself, past the manifest's filter.
        for (address in listOf(
            "conduit://mic",
            "CONDUIT://mic",
            "conduit:mic",
            "conduit://camera?q=x",
            "conduit://settings",
            "conduit://"
        )) {
            val taken = conduitLinkIntent(link(address), isRecreated = false)
            assertEquals(address, Intent.ACTION_MAIN, taken?.action)
            assertNull(address, taken?.data)
        }
    }

    @Test
    fun anyOtherIntentIsLeftAsItIs() {
        for (other in listOf(
            Intent(Intent.ACTION_MAIN),
            Intent(Intent.ACTION_SEND).putExtra(Intent.EXTRA_TEXT, "Kite repairs"),
            Intent(HOME_WIDGET_LAUNCH_ACTION, Uri.parse("conduit://mic")),
            Intent(Intent.ACTION_VIEW, Uri.parse("https://example.invalid/c/c1"))
        )) {
            assertSame(other, conduitLinkIntent(other, isRecreated = false))
        }
        assertNull(conduitLinkIntent(null, isRecreated = false))
    }
}
