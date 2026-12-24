package app.cogwheel.conduit

import android.Manifest
import android.app.Notification
import android.app.NotificationManager
import android.content.ComponentName
import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.os.Looper
import android.telecom.Connection
import android.telecom.TelecomManager
import com.hiennv.flutter_callkit_incoming.CallkitConnection
import com.hiennv.flutter_callkit_incoming.CallkitConstants
import com.hiennv.flutter_callkit_incoming.CallkitIncomingBroadcastReceiver
import com.hiennv.flutter_callkit_incoming.CallkitNotificationService
import com.hiennv.flutter_callkit_incoming.Data
import com.hiennv.flutter_callkit_incoming.FlutterCallkitIncomingPlugin
import com.hiennv.flutter_callkit_incoming.getDataActiveCalls
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.nio.ByteBuffer
import java.time.Duration
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowTelecomManager

/**
 * Drives flutter_callkit_incoming's real Android call flow with Telecom
 * creating the outgoing connection late, as it does on a device while it binds
 * the plugin's ConnectionService (issue #846).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], manifest = Config.NONE)
class TelecomCallBridgeFlowTest {
    private object Messenger : BinaryMessenger {
        override fun send(channel: String, message: ByteBuffer?) {}
        override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) {}
        override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {}
    }

    private class Answer : MethodChannel.Result {
        var answered = false
        var value: Any? = null

        override fun success(result: Any?) {
            answered = true
            value = result
        }

        override fun error(code: String, message: String?, details: Any?) =
            throw AssertionError("$code: $message")

        override fun notImplemented() = throw AssertionError("not implemented")
    }

    // Its receivers are the manifest's: taken off, as the tests hand the
    // plugin its broadcasts themselves.
    private val app = RuntimeEnvironment.getApplication()
        .also { shadowOf(it).clearRegisteredReceivers() }
    private var delivered = 0

    /** Hands the plugin's broadcasts to its receiver, as the system would. */
    private fun deliverBroadcasts(context: Context = app) {
        val intents = shadowOf(app).broadcastIntents
        while (delivered < intents.size) {
            CallkitIncomingBroadcastReceiver().onReceive(context, intents[delivered++])
        }
        shadowOf(Looper.getMainLooper()).idle()
    }

    /** The plugin's one instance keeps the application of the test before. */
    private fun attachPlugin(): FlutterCallkitIncomingPlugin {
        FlutterCallkitIncomingPlugin.getInstance()?.let { kept ->
            for (field in listOf("context", "callkitNotificationManager", "callkitSoundPlayerManager")) {
                kept.javaClass.getDeclaredField(field).apply { isAccessible = true }.set(kept, null)
            }
        }
        FlutterCallkitIncomingPlugin.initSharedInstance(app, Messenger)
        return FlutterCallkitIncomingPlugin.getInstance()!!
    }

    private fun startCall(
        plugin: FlutterCallkitIncomingPlugin,
        id: String,
        receiving: Context = app,
        beforeItsBroadcast: () -> Unit = {},
    ) {
        val params = hashMapOf<String, Any?>(
            "id" to id,
            "nameCaller" to "Model",
            "appName" to "Conduit",
            "handle" to "Conduit AI",
            "type" to 0,
            "duration" to 7200000,
            // The plugin's own words are resources, which these tests lack.
            "callingNotification" to mapOf("subtitle" to "Calling", "callbackText" to "Hang Up"),
        )
        plugin.onMethodCall(MethodCall("startCall", params), Answer())
        beforeItsBroadcast()
        deliverBroadcasts(receiving)
    }

    private fun markConnected(plugin: FlutterCallkitIncomingPlugin, id: String) {
        plugin.onMethodCall(MethodCall("callConnected", hashMapOf("id" to id)), Answer())
        deliverBroadcasts()
    }

    private fun state(id: String): Int? = CallkitConnection.find(id)?.state

    private val telecom = shadowOf(app.getSystemService(TelecomManager::class.java))

    private fun lateTelecomPlugin(): FlutterCallkitIncomingPlugin {
        shadowOf(app).grantPermissions(Manifest.permission.MANAGE_OWN_CALLS, Manifest.permission.CALL_PHONE)
        telecom.setCallRequestMode(ShadowTelecomManager.CallRequestMode.MANUAL)
        return attachPlugin()
    }

    private fun createCall() = telecom.allowOutgoingCall(telecom.allOutgoingCalls.last())

    private fun activityBridge() = TelecomCallBridge(app).apply { setup(Messenger) }

    private val service = Robolectric.buildService(CallkitNotificationService::class.java)

    /** Hands the notification's service the starts asked for, as Android would. */
    private fun deliverServiceStarts() {
        while (true) {
            val start = shadowOf(app).nextStartedService ?: return
            service.get().onStartCommand(start, 0, 1)
        }
    }

    @Before
    fun createService() {
        service.create()
    }

    /** Also forgets the starts it was not handed, as those are static. */
    @After
    fun destroyService() {
        service.destroy()
    }

    private fun assertEnded(id: String, connection: Connection?) {
        assertEquals(Connection.STATE_DISCONNECTED, connection?.state)
        assertNull(state(id))
        assertTrue(getDataActiveCalls(app).isEmpty())
        assertEquals(
            CallkitNotificationService::class.java.name,
            shadowOf(app).nextStoppedService?.component?.className,
        )
    }

    @Test
    fun theCallEndsWithTheActivityItRunsIn() {
        val plugin = lateTelecomPlugin()
        val bridge = activityBridge()
        startCall(plugin, "running")
        deliverServiceStarts()
        createCall()
        markConnected(plugin, "running")
        val connection = CallkitConnection.find("running")
        assertEquals(Connection.STATE_ACTIVE, connection?.state)

        bridge.dispose()

        assertEnded("running", connection)
    }

    @Test
    fun aCallTelecomCreatesTooLateIsRefused() {
        val plugin = lateTelecomPlugin()
        val bridge = activityBridge()
        startCall(plugin, "late")
        deliverServiceStarts()

        bridge.dispose()
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMinutes(1))

        assertEquals(Connection.STATE_DISCONNECTED, createCall()?.state)
        assertNull(state("late"))
    }

    @Test
    fun aCallEndedBeforeItsBroadcastIsNeverStarted() {
        val plugin = lateTelecomPlugin()
        val bridge = activityBridge()

        startCall(plugin, "ended", beforeItsBroadcast = bridge::dispose)

        assertTrue(telecom.allOutgoingCalls.isEmpty())
        assertNull(shadowOf(app).nextStartedService)
        assertTrue(getDataActiveCalls(app).isEmpty())
    }

    @Test
    fun aCallWhoseNotificationAndroidRefusesIsStillTheAppsToEnd() {
        val plugin = lateTelecomPlugin()
        val bridge = activityBridge()
        val refusing = object : ContextWrapper(app) {
            override fun startForegroundService(service: Intent): ComponentName? =
                throw IllegalStateException("refused")
        }
        startCall(plugin, "bare", receiving = refusing)
        createCall()
        val connection = CallkitConnection.find("bare")
        assertEquals(Connection.STATE_DIALING, connection?.state)
        // Connected, the plugin posts the notification without its service.
        markConnected(plugin, "bare")
        val notifications = app.getSystemService(NotificationManager::class.java)
        notifications.notify(1, Notification.Builder(app, "other").build())
        assertEquals(setOf(1, "bare".hashCode()), postedIds(notifications))

        bridge.dispose()

        assertEnded("bare", connection)
        assertEquals(setOf(1), postedIds(notifications))
    }

    @Test
    fun aStartAndroidRefusesWithoutAnExceptionIsNotWaitedFor() {
        val plugin = lateTelecomPlugin()
        val refusing = object : ContextWrapper(app) {
            override fun startForegroundService(service: Intent): ComponentName? = null
        }
        val bridge = activityBridge()
        startCall(plugin, "refused", receiving = refusing)
        startCall(plugin, "next")
        deliverServiceStarts()
        createCall()
        val connection = CallkitConnection.find("next")

        bridge.dispose()

        assertEnded("next", connection)
    }

    private fun postedIds(notifications: NotificationManager) =
        notifications.activeNotifications.map { it.id }.toSet()

    @Test
    fun aCallEndedBeforeItIsMarkedConnectedPostsNoNotification() {
        val plugin = lateTelecomPlugin()
        val bridge = activityBridge()
        startCall(plugin, "ended")
        createCall()
        plugin.onMethodCall(MethodCall("callConnected", hashMapOf("id" to "ended")), Answer())

        bridge.dispose()
        deliverBroadcasts()

        val notifications = app.getSystemService(NotificationManager::class.java)
        assertTrue(postedIds(notifications).isEmpty())
    }

    @Test
    fun aCallStartedFromNativeCodeStarts() {
        val plugin = lateTelecomPlugin()

        plugin.startCall(Data(mapOf("id" to "native", "handle" to "Conduit AI")))
        deliverBroadcasts()
        createCall()

        assertEquals(Connection.STATE_DIALING, state("native"))
    }

    /** Stopped before it is in the foreground, Android would end the app. */
    @Test
    fun aNotificationStillOnItsWayTakesItselfDown() {
        val plugin = lateTelecomPlugin()
        val bridge = activityBridge()
        startCall(plugin, "early")
        createCall()

        bridge.dispose()
        assertNull(state("early"))
        assertNull(shadowOf(app).nextStoppedService)

        deliverServiceStarts()
        val shadow = shadowOf(service.get())
        assertNotNull(shadow.lastForegroundNotification)
        assertTrue(shadow.isStoppedBySelf)
    }

    @Test
    fun theAppStartsWithoutTheCallsLeftOver() {
        val plugin = lateTelecomPlugin()
        startCall(plugin, "left")
        deliverServiceStarts()
        createCall()
        val connection = CallkitConnection.find("left")

        activityBridge()

        assertEnded("left", connection)
    }

    @Test
    fun anActivityDestroyedLateLeavesTheNextOnesCall() {
        val plugin = lateTelecomPlugin()
        val old = activityBridge()
        activityBridge()
        startCall(plugin, "next")
        deliverServiceStarts()
        createCall()

        old.dispose()

        assertEquals(Connection.STATE_DIALING, state("next"))
        assertNull(shadowOf(app).nextStoppedService)
    }

    @Test
    fun aCallStartedMeanwhileKeepsItsNotification() {
        val plugin = lateTelecomPlugin()
        startCall(plugin, "left")
        activityBridge()
        startCall(plugin, "next")

        deliverServiceStarts()

        assertEquals(listOf("next"), getDataActiveCalls(app).map { it.id })
        assertFalse(shadowOf(service.get()).isStoppedBySelf)
        assertNull(shadowOf(app).nextStoppedService)
    }

    @Test
    fun connectsTheCallOnlyOnceTelecomHasCreatedIt() {
        val plugin = lateTelecomPlugin()
        val bridge = TelecomCallBridge(app)

        // The plugin drops a connected signal that beats Telecom's connection,
        // and the call stays dialing once the connection does arrive.
        startCall(plugin, "early")
        markConnected(plugin, "early")
        telecom.allowOutgoingCall(telecom.allOutgoingCalls.last())
        assertEquals(Connection.STATE_DIALING, state("early"))

        // The bridge answers once Telecom has created the connection, and the
        // call goes active when connected after that.
        startCall(plugin, "waited")
        val waited = Answer()
        bridge.onMethodCall(MethodCall("awaitConnection", hashMapOf("callId" to "waited")), waited)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(500))
        assertFalse(waited.answered)

        telecom.allowOutgoingCall(telecom.allOutgoingCalls.last())
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(100))
        assertEquals(true, waited.value)
        markConnected(plugin, "waited")
        assertEquals(Connection.STATE_ACTIVE, state("waited"))
    }

    /**
     * Answering a phone call while ours still dials ends ours, as does a
     * headset's or a car's hang-up button.
     */
    @Test
    fun tellsTheAppOnceThatACallHasEnded() {
        shadowOf(app).grantPermissions(Manifest.permission.MANAGE_OWN_CALLS, Manifest.permission.CALL_PHONE)
        val telecom = shadowOf(app.getSystemService(TelecomManager::class.java))
        telecom.setCallRequestMode(ShadowTelecomManager.CallRequestMode.MANUAL)
        val plugin = attachPlugin()
        fun ended(id: String) = shadowOf(app).broadcastIntents.count {
            it.action == "${app.packageName}.${CallkitConstants.ACTION_CALL_ENDED}" &&
                it.getBundleExtra(CallkitConstants.EXTRA_CALLKIT_INCOMING_DATA)
                    ?.getString(CallkitConstants.EXTRA_CALLKIT_ID) == id
        }

        startCall(plugin, "by-system")
        telecom.allowOutgoingCall(telecom.allOutgoingCalls.last())
        CallkitConnection.find("by-system")!!.onDisconnect()
        deliverBroadcasts()
        assertNull(state("by-system"))
        assertEquals(1, ended("by-system"))

        startCall(plugin, "aborted")
        telecom.allowOutgoingCall(telecom.allOutgoingCalls.last())
        assertEquals(Connection.STATE_DIALING, state("aborted"))
        CallkitConnection.find("aborted")!!.onAbort()
        deliverBroadcasts()
        assertNull(state("aborted"))
        assertEquals(1, ended("aborted"))

        startCall(plugin, "by-app")
        telecom.allowOutgoingCall(telecom.allOutgoingCalls.last())
        plugin.onMethodCall(MethodCall("endCall", hashMapOf("id" to "by-app")), Answer())
        deliverBroadcasts()
        assertNull(state("by-app"))
        assertEquals(1, ended("by-app"))
    }

    /** Each end is a broadcast, and the other can come before it is delivered. */
    @Test
    fun aCallBothEndAtOnceIsEndedOnce() {
        val plugin = lateTelecomPlugin()
        for (appFirst in listOf(true, false)) {
            val id = "both-$appFirst"
            startCall(plugin, id)
            deliverServiceStarts()
            createCall()
            val connection = CallkitConnection.find(id)!!
            val sent = shadowOf(app).broadcastIntents.size
            val ends = listOf(
                { plugin.onMethodCall(MethodCall("endCall", hashMapOf("id" to id)), Answer()) },
                { connection.onDisconnect() },
            )
            (if (appFirst) ends else ends.reversed()).forEach { it() }

            val ended = shadowOf(app).broadcastIntents.drop(sent).count {
                it.action == "${app.packageName}.${CallkitConstants.ACTION_CALL_ENDED}"
            }
            assertEquals("app first: $appFirst", 1, ended)
            deliverBroadcasts()
            assertEnded(id, connection)
        }
    }

    /** Telecom's own end can come after the app's, and says nothing new. */
    @Test
    fun aCallTheAppEndedIsNotEndedOnceMoreByTelecom() {
        val plugin = lateTelecomPlugin()
        val bridge = activityBridge()
        startCall(plugin, "gone")
        deliverServiceStarts()
        createCall()
        val connection = CallkitConnection.find("gone")!!

        bridge.dispose()
        val sent = shadowOf(app).broadcastIntents.size
        connection.onDisconnect()
        connection.onAbort()

        assertEquals(sent, shadowOf(app).broadcastIntents.size)
        assertEnded("gone", connection)
    }

    @Test
    fun givesUpOnACallTelecomNeverCreates() {
        val bridge = TelecomCallBridge(app)
        val waited = Answer()
        bridge.onMethodCall(MethodCall("awaitConnection", hashMapOf("callId" to "missing")), waited)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        assertEquals(false, waited.value)

        // A call Telecom never hosted is the coordinator's own to route, and
        // the route request answers at once now the lookup has settled.
        val routed = Answer()
        bridge.onMethodCall(
            MethodCall("routeAudio", hashMapOf("callId" to "missing", "speaker" to true)),
            routed,
        )
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(true, routed.answered)
        assertNull(routed.value)
    }
}
