package app.cogwheel.conduit

import android.media.AudioDeviceInfo
import android.media.AudioManager
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.AudioDeviceInfoBuilder

private const val SPEAKER = AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
private const val SCO = AudioDeviceInfo.TYPE_BLUETOOTH_SCO
private const val BLE = AudioDeviceInfo.TYPE_BLE_HEADSET

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [33])
class VoiceRouteBridgeTest {
    private val context = RuntimeEnvironment.getApplication()
    private val manager = context.getSystemService(AudioManager::class.java)
    private val bridge = VoiceRouteBridge(context)

    /** Whose choice it is outlives a bridge. */
    @After
    fun tearDown() = bridge.giveBackWhatIsLeft()

    private fun ask(method: String, arguments: Any? = null, of: VoiceRouteBridge = bridge): Any? {
        var answer: Any? = "nothing"
        of.onMethodCall(MethodCall(method, arguments), object : MethodChannel.Result {
            override fun success(result: Any?) { answer = result }
            override fun error(code: String, message: String?, details: Any?) { answer = code }
            override fun notImplemented() { answer = "not implemented" }
        })
        return answer
    }

    private fun has(vararg types: Int) = shadowOf(manager).setAvailableCommunicationDevices(
        types.map { AudioDeviceInfoBuilder.newBuilder().setType(it).build() },
    )

    @Test
    fun choosesTheFirstOfTheTypesThatIsThereAndGivesItBack() {
        for ((there, taken) in listOf(
            intArrayOf(SPEAKER, SCO) to SCO,
            intArrayOf(SPEAKER, SCO, BLE) to BLE,
            intArrayOf(SPEAKER) to null,
        )) {
            has(*there)
            assertEquals(there.toList(), ask("communicationDeviceTypes"))
            assertEquals(taken, ask("chooseCommunicationDevice", listOf(BLE, SCO)))
            assertEquals(taken, ask("communicationDeviceType"))
            ask("giveBackCommunicationDevice")
            assertEquals(null, ask("communicationDeviceType"))
        }
        assertEquals("not implemented", ask("other"))
    }

    @Test
    fun aWindowThatGoesGivesBackItsOwnRouteAlone() {
        has(SPEAKER, SCO)
        ask("setCommunicationMode", true)
        ask("chooseCommunicationDevice", listOf(SCO))
        // Another window is there, and has no call.
        VoiceRouteBridge(context)
        bridge.giveBackWhatIsLeft()
        assertEquals(null, manager.communicationDevice)
        assertEquals(AudioManager.MODE_NORMAL, manager.mode)
        // What it was still asked for comes too late.
        assertEquals(null, ask("chooseCommunicationDevice", listOf(SCO)))
        ask("setCommunicationMode", true)
        assertEquals(AudioManager.MODE_NORMAL, ask("audioMode"))

        val older = VoiceRouteBridge(context)
        ask("chooseCommunicationDevice", listOf(SCO), of = older)
        val newer = VoiceRouteBridge(context)
        ask("chooseCommunicationDevice", listOf(SPEAKER), of = newer)
        ask("setCommunicationMode", true, of = older)
        ask("setCommunicationMode", true, of = newer)
        ask("giveBackCommunicationDevice", of = older)
        ask("setCommunicationMode", false, of = older)
        assertEquals(SPEAKER, manager.communicationDevice?.type)
        older.giveBackWhatIsLeft()
        assertEquals(SPEAKER, manager.communicationDevice?.type)
        assertEquals(AudioManager.MODE_IN_COMMUNICATION, manager.mode)
        newer.giveBackWhatIsLeft()
        assertEquals(null, manager.communicationDevice)
        assertEquals(AudioManager.MODE_NORMAL, manager.mode)
    }

    @Test
    fun aWindowThatGoesLeavesTheModeToANewerOne() {
        has(SPEAKER, SCO)
        ask("setCommunicationMode", true)
        ask("chooseCommunicationDevice", listOf(SCO))
        // The newer one's call sets its mode before it chooses a device.
        val newer = VoiceRouteBridge(context)
        ask("setCommunicationMode", true, of = newer)
        bridge.giveBackWhatIsLeft()
        assertEquals(null, manager.communicationDevice)
        assertEquals(AudioManager.MODE_IN_COMMUNICATION, manager.mode)
        ask("setCommunicationMode", false, of = newer)
        assertEquals(AudioManager.MODE_NORMAL, manager.mode)
    }

    @Test
    @Config(sdk = [30])
    fun anOlderAndroidHasNoDevicesAndGetsItsModeBack() {
        assertEquals(emptyList<Int>(), ask("communicationDeviceTypes"))
        assertEquals("UNSUPPORTED", ask("communicationDeviceType"))
        assertEquals("UNSUPPORTED", ask("chooseCommunicationDevice", listOf(SCO)))
        ask("setCommunicationMode", true)
        assertEquals(AudioManager.MODE_IN_COMMUNICATION, ask("audioMode"))
        bridge.giveBackWhatIsLeft()
        assertEquals(AudioManager.MODE_NORMAL, manager.mode)
    }
}
