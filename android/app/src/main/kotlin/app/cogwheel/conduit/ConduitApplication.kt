package app.cogwheel.conduit

import android.app.Application
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.res.Configuration
import android.os.Build
import androidx.annotation.RequiresApi
import app.cogwheel.conduit.push.FcmTransport
import app.cogwheel.conduit.push.PushNotifier
import java.util.concurrent.Executors

/**
 * Custom Application class to perform early initialization tasks.
 *
 * Pre-warms notification channels and (when opted in) FCM off the main thread
 * so cold launches reach Flutter's first frame without blocking on Binder,
 * SharedPreferences, or Firebase initialization. Background entry points
 * (`BackgroundStreamingService`, `PushNotifier`, `ConduitFirebaseMessagingService`)
 * also ensure their own channels/Firebase synchronously on demand.
 */
class ConduitApplication : Application() {

    override fun onCreate() {
        super.onCreate()
        val appContext = applicationContext
        startupExecutor.execute {
            createNotificationChannels()
            PushNotifier.ensureChannel(appContext)
            FcmTransport.initializeIfOptedIn(appContext)
        }
    }

    /** The phone's language may have changed while Conduit was running. */
    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        startupExecutor.execute { createNotificationChannels() }
    }

    companion object {
        private val startupExecutor = Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, "conduit-app-startup").apply { isDaemon = true }
        }
        internal val streamingChannelLock = Any()
    }

    private fun createNotificationChannels() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return

        val notificationManager =
            getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        // Background streaming service channel: serialize with
        // BackgroundStreamingService startup so an upgrade from IMPORTANCE_MIN
        // never attempts to delete a channel held by an active foreground service.
        synchronized(streamingChannelLock) {
            if (!BackgroundStreamingService.isForegroundActive) {
                createChannelIfNeeded(
                    notificationManager,
                    channelId = BackgroundStreamingService.CHANNEL_ID,
                    channelName = getString(R.string.background_channel_name),
                    description = getString(R.string.background_channel_description),
                    importance = NotificationManager.IMPORTANCE_LOW,
                    recreateIfImportanceChanged = true,
                )
            }
        }

        // Voice call notification channel
        createChannelIfNeeded(
            notificationManager,
            channelId = "voice_call_channel",
            channelName = getString(R.string.voice_call_channel_name),
            description = getString(R.string.voice_call_channel_description),
            importance = NotificationManager.IMPORTANCE_HIGH,
        )
    }

    /** Makes the channel, or gives the one already there the current texts. */
    internal fun createChannelIfNeeded(
        manager: NotificationManager,
        channelId: String,
        channelName: String,
        description: String,
        importance: Int,
        recreateIfImportanceChanged: Boolean = false,
    ) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        manager.renameChannel(channelId, channelName, description)
        val existingChannel = manager.getNotificationChannel(channelId)
        if (existingChannel != null) {
            if (existingChannel.importance == importance) {
                return
            }
            if (!recreateIfImportanceChanged) {
                return
            }

            val canSafelyRecreate =
                existingChannel.importance == NotificationManager.IMPORTANCE_MIN &&
                    Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
                    !existingChannel.hasUserSetImportance()
            if (!canSafelyRecreate) {
                return
            }

            try {
                manager.deleteNotificationChannel(channelId)
            } catch (_: SecurityException) {
                // Android refuses to delete a channel currently used by a
                // running foreground service; skip upgrade until next launch.
                return
            }
        }

        val channel = NotificationChannel(channelId, channelName, importance).apply {
            this.description = description
            setShowBadge(false)
            enableLights(false)
            enableVibration(false)
            setSound(null, null)
            lockscreenVisibility = Notification.VISIBILITY_SECRET
        }

        manager.createNotificationChannel(channel)
    }
}

/**
 * Gives an existing channel the texts of the phone's current language. Android
 * keeps the ones it was created with until it is created again under the same
 * id, which leaves the user's own settings for it alone.
 */
@RequiresApi(Build.VERSION_CODES.O)
internal fun NotificationManager.renameChannel(id: String, name: String, description: String) {
    val channel = getNotificationChannel(id) ?: return
    if (channel.name?.toString() == name && channel.description == description) return
    channel.name = name
    channel.description = description
    createNotificationChannel(channel)
}
