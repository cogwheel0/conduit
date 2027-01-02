package app.cogwheel.conduit

import android.content.Context
import android.media.AudioManager
import android.os.Build
import android.util.Log
import androidx.annotation.RequiresApi
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import kotlin.concurrent.thread

/**
 * Sets the audio mode of a call or a dictation, chooses its communication device,
 * says which one is in use, and gives both back: one after the other, on a thread of
 * its own. Android 14 holds who chooses or gives back until that is done, Android 15
 * who asks, and both who sets the mode meanwhile.
 *
 * Every choice goes through here. Android gives back only what the same
 * [AudioManager] chose, so this is the application's, as audio_session's is.
 */
internal class VoiceRouteBridge(context: Context) : MethodChannel.MethodCallHandler {
    private val manager = context.applicationContext.getSystemService(AudioManager::class.java)
    private var isDisposed = false

    fun setup(messenger: BinaryMessenger) {
        MethodChannel(
            messenger,
            CHANNEL,
            StandardMethodCodec.INSTANCE,
            messenger.makeBackgroundTaskQueue(),
        ).setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "audioMode" -> return result.success(manager.mode)
            "setCommunicationMode" -> {
                synchronized(lock) { setCommunicationMode(call.arguments<Boolean>() == true) }
                return result.success(null)
            }
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
            if (call.method == "communicationDeviceTypes") return result.success(emptyList<Int>())
            return result.error("UNSUPPORTED", "Android 12 and newer have communication devices", null)
        }
        when (call.method) {
            "communicationDeviceTypes" ->
                result.success(manager.availableCommunicationDevices.map { it.type })
            "communicationDeviceType" -> result.success(manager.communicationDevice?.type)
            "chooseCommunicationDevice" ->
                result.success(choose(call.arguments<List<Int>>().orEmpty()))
            "giveBackCommunicationDevice" -> {
                synchronized(lock) { giveBack() }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun setCommunicationMode(on: Boolean) {
        if (on) {
            if (isDisposed) return
            manager.mode = AudioManager.MODE_IN_COMMUNICATION
            modeHolder = this
        } else {
            // As for the device below: this one came late.
            if (modeHolder != null && modeHolder !== this) return
            manager.mode = AudioManager.MODE_NORMAL
            modeHolder = null
        }
    }

    /** The type it took, the first of [types] that Android has and accepts. */
    @RequiresApi(Build.VERSION_CODES.S)
    private fun choose(types: List<Int>): Int? {
        synchronized(lock) {
            if (isDisposed) return null
            val available = manager.availableCommunicationDevices
            for (type in types) {
                for (device in available) {
                    if (device.type == type && manager.setCommunicationDevice(device)) {
                        holder = this
                        return type
                    }
                }
            }
            return null
        }
    }

    @RequiresApi(Build.VERSION_CODES.S)
    private fun giveBack() {
        // To Android both windows are one. This one came late.
        if (holder != null && holder !== this) return
        manager.clearCommunicationDevice()
        // Android 15 only begins with it, and answers this once it is done. Until then
        // what is asked on the main thread would wait for it, as it still can on
        // Android 13, which doesn't tell.
        manager.communicationDevice
        if (holder === this) holder = null
    }

    /**
     * The window goes, and the Dart side with it, which would have given the route and
     * the mode back. The process can stay.
     */
    fun dispose() {
        thread(name = "voice-route-dispose") { giveBackWhatIsLeft() }
    }

    internal fun giveBackWhatIsLeft() {
        synchronized(lock) {
            isDisposed = true
            // Either can be another window's by now, or nobody's.
            try {
                if (holder === this && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) giveBack()
                if (modeHolder === this) setCommunicationMode(false)
            } catch (error: RuntimeException) {
                Log.w("VoiceRouteBridge", "The voice route was not given back", error)
            }
        }
    }

    private companion object {
        const val CHANNEL = "app.cogwheel.conduit/voice_route"
        val lock = Any()

        /** Whose choice is in use. */
        var holder: VoiceRouteBridge? = null

        /** Who set communication mode. */
        var modeHolder: VoiceRouteBridge? = null
    }
}
