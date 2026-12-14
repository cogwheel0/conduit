package app.cogwheel.conduit

import android.app.Application
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.os.Build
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
                    channelName = "Background Service",
                    description = "Background service for Conduit",
                    importance = NotificationManager.IMPORTANCE_LOW,
                    recreateIfImportanceChanged = true,
                )
            }
        }

        // Voice call notification channel (used by VoiceCallNotificationService)
        createChannelIfNeeded(
            notificationManager,
            channelId = "voice_call_channel",
            channelName = "Voice Call",
            description = "Ongoing voice call notifications",
            importance = NotificationManager.IMPORTANCE_HIGH,
        )
    }

    private fun createChannelIfNeeded(
        manager: NotificationManager,
        channelId: String,
        channelName: String,
        description: String,
        importance: Int,
        recreateIfImportanceChanged: Boolean = false,
    ) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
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
