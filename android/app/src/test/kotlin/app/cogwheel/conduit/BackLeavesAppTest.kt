package app.cogwheel.conduit

import androidx.activity.ComponentActivity
import androidx.activity.OnBackPressedCallback
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], manifest = Config.NONE)
class BackLeavesAppTest {
    class RecordingActivity : ComponentActivity() {
        val moves = mutableListOf<Boolean>()

        override fun moveTaskToBack(nonRoot: Boolean): Boolean {
            moves += nonRoot
            return true
        }
    }

    @Test
    fun backMovesTheTaskAwayOnceNothingElseWantsIt() {
        val activity = Robolectric.buildActivity(RecordingActivity::class.java).get()
        activity.keepRunningAfterBack()
        var flutterBacks = 0
        val flutter = object : OnBackPressedCallback(true) {
            override fun handleOnBackPressed() {
                flutterBacks++
            }
        }
        activity.onBackPressedDispatcher.addCallback(flutter)

        activity.onBackPressedDispatcher.onBackPressed()
        assertEquals(1, flutterBacks)
        assertEquals(emptyList<Boolean>(), activity.moves)

        // Flutter steps aside like this when the app is to be left.
        flutter.isEnabled = false
        activity.onBackPressedDispatcher.onBackPressed()
        assertEquals(1, flutterBacks)
        assertEquals(listOf(true), activity.moves)
        assertFalse(activity.isFinishing)
    }
}
