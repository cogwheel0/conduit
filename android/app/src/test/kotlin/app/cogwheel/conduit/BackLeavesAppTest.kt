package app.cogwheel.conduit

import android.content.ComponentName
import android.content.Intent
import android.content.IntentFilter
import android.net.Uri
import androidx.activity.ComponentActivity
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE)
class BackLeavesAppTest {
    @Before
    fun installHomeApp() {
        val home = ComponentName(HOME, "$HOME.Home")
        shadowOf(RuntimeEnvironment.getApplication().packageManager).apply {
            addActivityIfNotPresent(home)
            addIntentFilterForActivity(
                home,
                IntentFilter(Intent.ACTION_MAIN).apply {
                    addCategory(Intent.CATEGORY_HOME)
                    addCategory(Intent.CATEGORY_DEFAULT)
                },
            )
        }
    }

    /** The start a home app makes from an icon. */
    private fun fromIcon() = Intent(Intent.ACTION_MAIN)
        .addCategory(Intent.CATEGORY_LAUNCHER)
        .startedBy(HOME)

    private fun Intent.startedBy(app: String) =
        putExtra(Intent.EXTRA_REFERRER, Uri.parse("android-app://$app"))

    private fun start(intent: Intent) =
        Robolectric.buildActivity(ComponentActivity::class.java, intent).get().apply {
            keepRunningAfterBack()
        }

    private fun assertBackKeepsTheActivity(start: String, intent: Intent) {
        val activity = start(intent)
        assertTrue(start, activity.onBackPressedDispatcher.hasEnabledCallbacks())
        activity.onBackPressedDispatcher.onBackPressed()
        assertFalse(start, activity.isFinishing)
    }

    @Test
    @Config(sdk = [34])
    fun androidHandlesBackAfterAStartFromTheIcon() {
        assertFalse(start(fromIcon()).onBackPressedDispatcher.hasEnabledCallbacks())
    }

    @Test
    @Config(sdk = [34])
    fun backKeepsTheActivityWhereAndroidWouldFinishIt() {
        mapOf(
            "MAIN + DEFAULT + LAUNCHER" to fromIcon().addCategory(Intent.CATEGORY_DEFAULT),
            "MAIN without a category" to Intent(Intent.ACTION_MAIN).startedBy(HOME),
            "with data" to fromIcon().setData(Uri.parse("conduit://example")),
            "with a type" to fromIcon().setType("text/plain"),
            "a share" to Intent(Intent.ACTION_SEND).startedBy(HOME),
            "another app" to fromIcon().startedBy("com.example.store"),
            "an unknown app" to fromIcon().apply { removeExtra(Intent.EXTRA_REFERRER) },
            "Recents" to fromIcon().addFlags(Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY),
        ).forEach { (start, intent) -> assertBackKeepsTheActivity(start, intent) }
    }

    @Test
    @Config(sdk = [30, 33])
    fun backKeepsTheActivityBeforeAndroid14() =
        assertBackKeepsTheActivity("icon", fromIcon())

    private companion object {
        const val HOME = "com.example.home"
    }
}
