package app.cogwheel.conduit

import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import java.net.NetworkInterface
import org.json.JSONArray
import org.json.JSONObject

/**
 * Tells the inbuilt Tailscale node which networks the phone has: once when
 * Dart listens, and on each change of the default network.
 *
 * Android 11 and later refuse Go the socket it would list them with. The JSON
 * is read by native/tailscale/networks.go.
 */
class TailscaleNetworksPlugin(
    private var connectivity: ConnectivityManager? = null,
    private val readInterfaces: () -> JSONArray = ::readNetworkInterfaces,
) : FlutterPlugin, EventChannel.StreamHandler {
    private val mainHandler = Handler(Looper.getMainLooper())
    private var channel: EventChannel? = null
    private var sink: EventChannel.EventSink? = null
    private var callback: ConnectivityManager.NetworkCallback? = null
    private var worker: HandlerThread? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        connectivity = binding.applicationContext.getSystemService(ConnectivityManager::class.java)
        channel = EventChannel(binding.binaryMessenger, "app.cogwheel.conduit/tailscale_networks")
            .also { it.setStreamHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setStreamHandler(null)
        channel = null
        onCancel(null)
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        onCancel(null)
        val connectivity = connectivity ?: return
        sink = events
        val thread = HandlerThread("tailscale-networks").apply { start() }
        worker = thread
        val handler = Handler(thread.looper)

        // Whether the callback has spoken. Read and set on the worker only.
        var reported = false

        fun publish(initial: Boolean = false, defaultNetwork: () -> LinkProperties?) {
            handler.post {
                if (initial && reported) return@post
                if (!initial) reported = true
                val networks = JSONObject()
                    .put("defaultInterface", defaultNetwork()?.interfaceName ?: "")
                    .put("interfaces", readInterfaces())
                    .toString()
                mainHandler.post { if (sink === events) events.success(networks) }
            }
        }

        callback = object : ConnectivityManager.NetworkCallback() {
            // Before Android 8 the link properties below do not follow by
            // themselves; from 8 on they do, and are the ones in order.
            override fun onAvailable(network: Network) =
                publish { connectivity.getLinkProperties(network) }

            override fun onLinkPropertiesChanged(network: Network, link: LinkProperties) =
                publish { link }

            // Never for a network that another has already replaced.
            override fun onLost(network: Network) = publish { null }
        }.also(connectivity::registerDefaultNetworkCallback)
        // So the node has a list even when there is no network, which the
        // callback says nothing about. Read once the callback is registered:
        // a change between the two would be missed. What the callback has
        // already reported stands: an app that is blocked, as by Data Saver,
        // reads no active network.
        publish(initial = true) { connectivity.getLinkProperties(connectivity.activeNetwork) }
    }

    override fun onCancel(arguments: Any?) {
        callback?.let { connectivity?.unregisterNetworkCallback(it) }
        callback = null
        sink = null
        worker?.quitSafely()
        worker = null
    }
}

/** An interface that goes away while it is read is left out. */
internal fun readNetworkInterfaces(): JSONArray {
    val all = JSONArray()
    val interfaces = runCatching { NetworkInterface.getNetworkInterfaces()?.toList() }.getOrNull()
    for (nif in interfaces.orEmpty()) {
        runCatching {
            JSONObject()
                .put("name", nif.name)
                .put("index", nif.index)
                .put("mtu", nif.mtu)
                .put("up", nif.isUp)
                .put("loopback", nif.isLoopback)
                .put("addresses", JSONArray(nif.interfaceAddresses.mapNotNull { address ->
                    // A link-local address carries its interface: fe80::1%wlan0.
                    address?.address?.hostAddress?.substringBefore('%')
                        ?.let { "$it/${address.networkPrefixLength}" }
                }))
        }.onSuccess(all::put)
    }
    return all
}
