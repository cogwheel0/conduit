package app.cogwheel.conduit

import androidx.activity.ComponentActivity
import androidx.activity.OnBackPressedCallback

/**
 * Makes back from the first screen leave the app running, as Home does.
 *
 * Android may otherwise finish the activity, and with it the Flutter engine
 * and the call, recording or answer running in it. Whether it does depends on
 * its version and on how the app was last opened, which an app is not told. So
 * back always comes here, at the price of the home screen's preview during the
 * gesture.
 *
 * Call before `super.onCreate`: callbacks added later, Flutter's among them,
 * come first.
 */
internal fun ComponentActivity.keepRunningAfterBack() {
    onBackPressedDispatcher.addCallback(object : OnBackPressedCallback(true) {
        override fun handleOnBackPressed() {
            moveTaskToBack(true)
        }
    })
}
