package app.cogwheel.conduit

import android.content.Intent
import io.flutter.plugin.common.BinaryMessenger
import java.nio.ByteBuffer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.android.controller.ServiceController
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowPowerManager

/**
 * Android kills the app when stopService() reaches a service that was asked for
 * with startForegroundService() and has not called startForeground() yet. The
 * system delivers a start only later, so these tests deliver it by hand.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], manifest = Config.NONE)
class BackgroundStreamingServiceStopTest {
    private object SilentMessenger : BinaryMessenger {
        override fun send(channel: String, message: ByteBuffer?) = Unit

        override fun send(
            channel: String,
            message: ByteBuffer?,
            callback: BinaryMessenger.BinaryReply?,
        ) = Unit

        override fun setMessageHandler(
            channel: String,
            handler: BinaryMessenger.BinaryMessageHandler?,
        ) = Unit
    }

    private val app = shadowOf(RuntimeEnvironment.getApplication())
    private val handler = BackgroundStreamingHandler(
        Robolectric.buildActivity(MainActivity::class.java).get(),
    ).apply { setup(SilentMessenger) }

    /** Asks for the service and returns the start Android has yet to deliver. */
    private fun startCall(): Intent {
        val lease = PlatformBackgroundStreamLease(
            id = "call",
            kind = PlatformBackgroundStreamKind.VOICE,
            requiresMicrophone = true,
            startedAtMillis = 0L,
        )
        handler.startBackgroundExecution(
            PlatformBackgroundStartRequest(
                streamIds = listOf("call"),
                requiresMicrophone = true,
                leases = listOf(lease),
            ),
        )
        return app.nextStartedService
    }

    private fun endCall() =
        handler.stopBackgroundExecution(PlatformBackgroundStopRequest(listOf("call")))

    private fun createService(): ServiceController<BackgroundStreamingService> =
        Robolectric.buildService(BackgroundStreamingService::class.java).create()

    private fun ServiceController<BackgroundStreamingService>.deliver(start: Intent, id: Int) =
        get().onStartCommand(start, 0, id)

    @Test
    fun aStopWaitsUntilTheServiceIsUp() {
        val start = startCall()
        endCall()
        assertNull("stopped before it was up", app.nextStoppedService)

        val service = createService()
        assertNotNull(shadowOf(service.get()).lastForegroundNotification)
        service.deliver(start, 1)

        assertTrue(shadowOf(service.get()).isStoppedBySelf)
        assertTrue(shadowOf(service.get()).isForegroundStopped)
        assertFalse(ShadowPowerManager.getLatestWakeLock()?.isHeld == true)
        assertNull(app.nextStoppedService)

        // The next call starts afresh, and a service that is up stops at once.
        val next = startCall()
        val nextService = createService()
        nextService.deliver(next, 1)
        assertFalse(shadowOf(nextService.get()).isStoppedBySelf)
        assertTrue(ShadowPowerManager.getLatestWakeLock().isHeld)
        endCall()
        assertEquals(
            BackgroundStreamingService::class.java.name,
            app.nextStoppedService?.component?.className,
        )
        nextService.destroy()
        assertFalse(ShadowPowerManager.getLatestWakeLock().isHeld)
    }

    @Test
    fun aNewStartTakesBackAWaitingStop() {
        val first = startCall()
        endCall()
        val second = startCall()
        assertNull("stopped before it was up", app.nextStoppedService)

        val service = createService()
        service.deliver(first, 1)
        assertFalse(shadowOf(service.get()).isStoppedBySelf)

        // The second start is still on its way, so a stop waits for that one.
        endCall()
        assertNull(app.nextStoppedService)
        val third = startCall()
        service.deliver(second, 2)
        service.deliver(third, 3)
        assertFalse(shadowOf(service.get()).isStoppedBySelf)
        assertTrue(ShadowPowerManager.getLatestWakeLock().isHeld)

        endCall()
        assertNotNull(app.nextStoppedService)
        service.destroy()
    }
}
