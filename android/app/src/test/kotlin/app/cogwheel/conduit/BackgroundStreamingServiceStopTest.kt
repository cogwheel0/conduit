package app.cogwheel.conduit

import android.content.ComponentName
import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Looper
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
import org.robolectric.util.ReflectionHelpers

/**
 * Android kills the app when stopService() reaches a service that was asked for
 * with startForegroundService() and has not called startForeground() yet. The
 * system delivers a start only later, so these tests deliver it by hand.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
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

    private fun requestStart(vararg ids: String) =
        handler.startBackgroundExecution(
            PlatformBackgroundStartRequest(
                streamIds = ids.toList(),
                requiresMicrophone = true,
                leases = ids.map {
                    PlatformBackgroundStreamLease(
                        id = it,
                        kind = PlatformBackgroundStreamKind.VOICE,
                        requiresMicrophone = true,
                        startedAtMillis = 0L,
                    )
                },
            ),
        )

    /** Asks for the service and returns the start Android has yet to deliver. */
    private fun startCall(vararg ids: String = arrayOf("call")): Intent {
        requestStart(*ids)
        return app.nextStartedService
    }

    /** A start refused without an exception, as with the battery use restricted. */
    private fun refuseStart() {
        val context = ReflectionHelpers.getField<Context>(handler, "context")
        ReflectionHelpers.setField(
            handler,
            "context",
            object : ContextWrapper(context) {
                override fun startForegroundService(service: Intent): ComponentName? = null
            },
        )
        runCatching { requestStart("call") }
        ReflectionHelpers.setField(handler, "context", context)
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

    @Test
    fun aStartAndroidRefusesCountsAsNone() {
        val first = startCall()
        endCall()
        refuseStart()

        // The stop from before still holds for the start that does arrive.
        val service = createService()
        service.deliver(first, 1)
        assertTrue(shadowOf(service.get()).isStoppedBySelf)

        // And nothing is on its way any more, so a stop need not wait.
        endCall()
        assertNotNull(app.nextStoppedService)
    }

    @Test
    fun aRefusedStartStopsTheOneBeforeIt() {
        val first = startCall()
        refuseStart()
        assertNull("stopped before it was up", app.nextStoppedService)

        val service = createService()
        service.deliver(first, 1)
        assertTrue(shadowOf(service.get()).isStoppedBySelf)
        service.destroy()

        // One that is up already is stopped at once.
        val next = createService()
        next.deliver(startCall(), 1)
        refuseStart()
        assertNotNull(app.nextStoppedService)
        next.destroy()
    }

    @Test
    fun aServiceThatFailedAndThenComesUpIsStopped() {
        val start = startCall()
        val service = Robolectric.buildService(BackgroundStreamingService::class.java)
        shadowOf(service.get()).setThrowInStartForeground(IllegalStateException("refused"))
        service.create()
        // The handler hears of the failure and forgets the call.
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(0L, handler.getActiveStreamCount())

        shadowOf(service.get()).setThrowInStartForeground(null)
        service.deliver(start, 1)
        assertTrue(shadowOf(service.get()).isStoppedBySelf)
        service.destroy()
    }

    @Test
    fun aWaitingStopTriesTheForegroundAgainFirst() {
        for (refusedAgain in listOf(false, true)) {
            val start = startCall()
            endCall()
            val service = Robolectric.buildService(BackgroundStreamingService::class.java)
            val shadow = shadowOf(service.get())
            shadow.setThrowInStartForeground(IllegalStateException("refused"))
            service.create()
            assertNull(shadow.lastForegroundNotification)

            if (!refusedAgain) shadow.setThrowInStartForeground(null)
            service.deliver(start, 1)

            // The foreground is left only if this second attempt entered it.
            assertEquals(!refusedAgain, shadow.isForegroundStopped)
            assertTrue(shadow.isStoppedBySelf)
            service.destroy()
        }
    }

    /** Android ends the app unless the service stops as its day's time is used up. */
    @Test
    fun theServiceStopsAtAndroidsOwnTimeLimit() {
        val service = createService()
        service.deliver(startCall(), 1)
        assertTrue(ShadowPowerManager.getLatestWakeLock().isHeld)

        service.get().onTimeout(1, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)

        assertTrue(shadowOf(service.get()).isForegroundStopped)
        assertTrue(shadowOf(service.get()).isStoppedBySelf)
        assertFalse(ShadowPowerManager.getLatestWakeLock().isHeld)
        service.destroy()
    }

    @Test
    fun aKeepAliveLeavesAWaitingStopAlone() {
        val service = createService()
        service.deliver(startCall("call", "note"), 1)
        ReflectionHelpers.setField(handler, "isActivityForeground", false)

        // Both places that send one: a lease ending, and the regular keep-alive.
        handler.stopBackgroundExecution(PlatformBackgroundStopRequest(listOf("note")))
        handler.keepAlive(PlatformBackgroundKeepAliveRequest(streamCount = 1, leases = emptyList()))
        val keepAlives = listOf(app.nextStartedService, app.nextStartedService)
        val second = startCall()
        endCall()

        for (keepAlive in keepAlives) {
            assertEquals("KEEP_ALIVE", keepAlive.action)
            service.deliver(keepAlive, 2)
            assertFalse(shadowOf(service.get()).isStoppedBySelf)
        }
        service.deliver(second, 3)
        assertTrue(shadowOf(service.get()).isStoppedBySelf)
        assertNull(app.nextStoppedService)
        service.destroy()
    }
}
