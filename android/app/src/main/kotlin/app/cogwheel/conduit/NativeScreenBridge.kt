package app.cogwheel.conduit

import io.flutter.embedding.engine.FlutterEngine

/**
 * Answers Flutter's requests for a native screen. Android keeps every screen
 * in Flutter, so each one is unavailable and Flutter stays where it is.
 */
class NativeScreenBridge : NativeScreenHostApi {
    private var engine: FlutterEngine? = null

    fun setup(flutterEngine: FlutterEngine) {
        engine = flutterEngine
        NativeScreenHostApi.setUp(flutterEngine.dartExecutor.binaryMessenger, this)
    }

    fun dispose() {
        engine?.let { NativeScreenHostApi.setUp(it.dartExecutor.binaryMessenger, null) }
        engine = null
    }

    override fun present(
        request: PlatformNativeScreenRequest,
        callback: (Result<PlatformNativeScreenResult>) -> Unit,
    ) {
        val unavailable = PlatformNativeScreenResult(exit = PlatformNativeScreenExit.UNAVAILABLE)
        callback(Result.success(unavailable))
    }

    /** Nothing is ever shown here, so there is nothing to take away. */
    override fun dismiss() {}
}
