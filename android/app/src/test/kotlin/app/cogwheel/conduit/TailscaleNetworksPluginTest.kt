package app.cogwheel.conduit

import android.app.Application
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.os.HandlerThread
import android.os.Looper
import io.flutter.plugin.common.EventChannel
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.shadows.ShadowConnectivityManager
import org.robolectric.shadows.ShadowNetwork

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], manifest = Config.NONE, application = Application::class)
class TailscaleNetworksPluginTest {
    private val connectivity =
        RuntimeEnvironment.getApplication().getSystemService(ConnectivityManager::class.java)
    private val plugin = TailscaleNetworksPlugin(connectivity) { JSONArray(listOf("synthetic")) }
    private val network = ShadowNetwork.newInstance(7)
    private val sent = mutableListOf<JSONObject>()
    private val sink = object : EventChannel.EventSink {
        override fun success(event: Any?) {
            sent += JSONObject(event as String)
        }

        override fun error(code: String, message: String?, details: Any?) = Unit

        override fun endOfStream() = Unit
    }

    @Before
    fun offline() = shadowOf(connectivity).setActiveNetworkInfo(null)

    @After
    fun stop() = plugin.onCancel(null)

    @Test
    fun aPhoneWithoutANetworkStillSendsAList() {
        plugin.onListen(null, sink)
        settle()

        assertEquals(listOf(""), defaults())
        assertEquals("synthetic", sent.single().getJSONArray("interfaces").getString(0))
    }

    @Test
    fun aNetworkThatComesChangesOrGoesIsSentInOrder() {
        plugin.onListen(null, sink)
        val callback = shadowOf(connectivity).networkCallbacks.single()
        callback.onLinkPropertiesChanged(network, link("wlan0"))
        callback.onLinkPropertiesChanged(network, link("rmnet0"))
        callback.onLost(network)
        settle()

        assertEquals(listOf("", "wlan0", "rmnet0", ""), defaults())
    }

    @Test
    fun aNewDefaultNetworkIsSentWithoutItsLinkPropertiesFollowing() {
        plugin.onListen(null, sink)
        shadowOf(connectivity).setLinkProperties(network, link("rmnet0"))
        shadowOf(connectivity).networkCallbacks.single().onAvailable(network)
        settle()

        assertEquals(listOf("", "rmnet0"), defaults())
    }

    @Test
    @Config(shadows = [ReadsBeforeRegistering::class])
    fun aNetworkThatGoesWhileTheCallbackIsRegisteredIsNotKept() {
        shadowOf(connectivity).setLinkProperties(null, link("wlan0"))
        plugin.onListen(null, sink)
        settle()

        assertEquals(listOf(""), defaults())
    }

    /** While the app is blocked, as by Data Saver, it has no active network. */
    @Test
    @Config(shadows = [ReportsWhileRegistering::class])
    fun aNetworkTheCallbackReportsIsKeptWhileTheAppIsBlocked() {
        plugin.onListen(null, sink)
        settle()

        assertEquals(listOf("wlan0"), defaults())
    }

    @Test
    fun nothingIsSentOrRegisteredOnceDartStopsListening() {
        plugin.onListen(null, sink)
        val callback = shadowOf(connectivity).networkCallbacks.single()
        val worker = worker()
        assertNotNull(worker)
        plugin.onCancel(null)
        callback.onLinkPropertiesChanged(network, link("wlan0"))
        worker!!.join()
        shadowOf(Looper.getMainLooper()).idle()

        assertTrue(shadowOf(connectivity).networkCallbacks.isEmpty())
        assertTrue(sent.isEmpty())
    }

    /** Lets the worker do what it already has, then loses the network. */
    @Implements(ConnectivityManager::class)
    class ReadsBeforeRegistering : ShadowConnectivityManager() {
        @Implementation
        override fun registerDefaultNetworkCallback(callback: ConnectivityManager.NetworkCallback) {
            shadowOf(worker()!!.looper).idle()
            setLinkProperties(null, null)
            super.registerDefaultNetworkCallback(callback)
        }
    }

    /** Reports the default network before the app reads anything itself. */
    @Implements(ConnectivityManager::class)
    class ReportsWhileRegistering : ShadowConnectivityManager() {
        @Implementation
        override fun registerDefaultNetworkCallback(callback: ConnectivityManager.NetworkCallback) {
            super.registerDefaultNetworkCallback(callback)
            callback.onLinkPropertiesChanged(
                ShadowNetwork.newInstance(7),
                LinkProperties().apply { interfaceName = "wlan0" },
            )
        }
    }

    private fun link(name: String) = LinkProperties().apply { interfaceName = name }

    private fun defaults() = sent.map { it.getString("defaultInterface") }

    private fun settle() {
        shadowOf(worker()!!.looper).idle()
        shadowOf(Looper.getMainLooper()).idle()
    }
}

private fun worker() = Thread.getAllStackTraces().keys
    .filterIsInstance<HandlerThread>()
    .lastOrNull { it.name == "tailscale-networks" }
