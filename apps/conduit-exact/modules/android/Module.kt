package exact.app

import android.content.Context
import dev.exact.canvas.ExactModule
import dev.exact.canvas.ExactReply
import dev.exact.canvas.Native
import io.flutter.embedding.engine.FlutterEngine
import java.io.File
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugins.GeneratedPluginRegistrant
import org.json.JSONObject

// Activity recreation must not open another database or start another outbox.
private object Core {
    private var channel: MethodChannel? = null
    private val pending = mutableListOf<(MethodChannel) -> Unit>()
    private var ready = false
    var changed: ((String) -> Unit)? = null

    fun connect(context: Context, send: (MethodChannel) -> Unit) {
        if (ready) return send(checkNotNull(channel))
        pending.add(send)
        if (channel != null) return
        // R8 cannot see the default reflective registration in the Exact host.
        val engine = FlutterEngine(context, null, false)
        GeneratedPluginRegistrant.registerWith(engine)
        val bridge = MethodChannel(engine.dartExecutor.binaryMessenger, "app.conduit.exact/protocol")
        channel = bridge
        bridge.setMethodCallHandler { call, reply ->
            when (call.method) {
                "ready" -> {
                    val directory = if (Native.scratchStorage()) {
                        Native.appRoot(0)?.let { File(it, "conduitd").path }
                    } else ""
                    reply.success(directory)
                    ready = true
                    val requests = pending.toList()
                    pending.clear()
                    requests.forEach { it(bridge) }
                    return@setMethodCallHandler
                }
                "changed" -> changed?.invoke(call.arguments as String)
                else -> return@setMethodCallHandler reply.notImplemented()
            }
            reply.success(null)
        }
        engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
    }
}

class Module : ExactModule() {
    private val notify: (String) -> Unit = { topic -> context.changed(topic) }

    override fun later(request: JSONObject, reply: ExactReply) {
        if (request.optString("method") == "previewImage") {
            val params = request.optJSONObject("params") ?: return reply.fail("No file")
            val temporary = Native.appRoot(2) ?: return reply.fail("No temporary storage")
            params.put("localRoot", temporary)
        }
        if (request.optString("method") == "upload") {
            val params = request.optJSONObject("params") ?: return reply.fail("No file")
            val temporary = Native.appRoot(2) ?: return reply.fail("No temporary storage")
            val name = params.optString("picked").removePrefix("app:/tmp/picked/")
            val file = runCatching {
                val root = File(temporary, "picked").canonicalFile
                File(root, name).canonicalFile.takeIf { it.parentFile == root && it.isFile }
            }.getOrNull() ?: return reply.fail("Invalid file")
            params.put("localFile", file.path)
        }
        Core.changed = notify
        Core.connect(context.application) { channel ->
            channel.invokeMethod("rpc", request.toString(), object : MethodChannel.Result {
                override fun success(result: Any?) {
                    val response = runCatching { JSONObject(result as String) }.getOrNull()
                    if (response == null) reply.fail("Invalid core response") else reply.send(response)
                }
                override fun error(code: String, message: String?, details: Any?) = reply.fail(code)
                override fun notImplemented() = reply.fail("Core unavailable")
            })
        }
    }

    override fun destroy() {
        if (Core.changed === notify) Core.changed = null
    }
}
