package app.cogwheel.conduit

import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.util.ReflectionHelpers

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], manifest = Config.NONE)
class NotificationChannelNameTest {
    private val context: Context = RuntimeEnvironment.getApplication()
    private val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

    @Test
    fun anExistingChannelTakesTheNewTextsAndKeepsItsSettings() {
        manager.createNotificationChannel(
            NotificationChannel("work", "Background Service", NotificationManager.IMPORTANCE_NONE)
                .apply { description = "Old" }
        )

        ConduitApplication().createChannelIfNeeded(
            manager,
            "work",
            "Hintergrunddienst",
            "Neu",
            NotificationManager.IMPORTANCE_LOW,
        )

        val channel = manager.getNotificationChannel("work")
        assertEquals("Hintergrunddienst", channel.name)
        assertEquals("Neu", channel.description)
        assertEquals(NotificationManager.IMPORTANCE_NONE, channel.importance)
    }

    @Test
    fun aChannelThatIsNotThereIsNotMade() {
        manager.renameChannel("work", "Hintergrunddienst", "Neu")
        assertNull(manager.getNotificationChannel("work"))
    }

    /** Android refuses to delete a channel its service is using. */
    @Test
    fun theChannelOfARunningServiceIsRenamedAndNotMadeAgain() {
        manager.createNotificationChannel(
            NotificationChannel(
                BackgroundStreamingService.CHANNEL_ID,
                "Old",
                NotificationManager.IMPORTANCE_MIN,
            )
        )
        val app = ConduitApplication()
        ReflectionHelpers.callInstanceMethod<Unit>(
            app,
            "attachBaseContext",
            ReflectionHelpers.ClassParameter.from(Context::class.java, context),
        )
        BackgroundStreamingService.isForegroundActive = true
        try {
            ReflectionHelpers.callInstanceMethod<Unit>(app, "createNotificationChannels")
        } finally {
            BackgroundStreamingService.isForegroundActive = false
        }

        val channel = manager.getNotificationChannel(BackgroundStreamingService.CHANNEL_ID)
        assertEquals(context.getString(R.string.background_channel_name), channel.name)
        assertEquals(NotificationManager.IMPORTANCE_MIN, channel.importance)
    }
}
